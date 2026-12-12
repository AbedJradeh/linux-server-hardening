#!/usr/bin/env bash
# Assertions for the backup/restore pipeline. Runs inside the runner container.
set -Eeuo pipefail

pass=0; fail=0
ok()   { echo "PASS: $*"; pass=$((pass + 1)); }
bad()  { echo "FAIL: $*"; fail=$((fail + 1)); }
check() { local d="$1"; shift; if "$@"; then ok "$d"; else bad "$d"; fi; }

export PGHOST=postgres PGPASSWORD=test-password-not-secret
export PG_MODE=host PG_DB=app PG_USER=app
export BACKUP_DIR=/tmp/backups LOCK_FILE=/tmp/pg-backup.lock LOCAL_KEEP=2 RETENTION_DAYS=30 REMOTE_PRUNE=true
export RCLONE_CONFIG=/dev/null
export RCLONE_CONFIG_OFFSITE_TYPE=s3 RCLONE_CONFIG_OFFSITE_PROVIDER=Minio
export RCLONE_CONFIG_OFFSITE_ENDPOINT=http://minio:9000 RCLONE_CONFIG_OFFSITE_REGION=us-east-1
export RCLONE_CONFIG_OFFSITE_ACCESS_KEY_ID=testaccesskey RCLONE_CONFIG_OFFSITE_SECRET_ACCESS_KEY=testsecretkey123
export RCLONE_CONFIG_OFFSITE_NO_CHECK_BUCKET=true
export REMOTE_PATH=offsite:backups/test-host/postgres
export HEARTBEAT_URL=http://127.0.0.1:8099/ping
export AGE_RECIPIENTS_FILE=/tmp/recipients.txt
export BACKUP_ENV_FILE=/nonexistent

python3 /opt/test/hb.py & sleep 0.5
for _ in $(seq 60); do curl -fs -o /dev/null "$RCLONE_CONFIG_OFFSITE_ENDPOINT/minio/health/live" && break; sleep 1; done
# NO_CHECK_BUCKET makes mkdir a no-op; turn it off for the one call that has to create the bucket.
RCLONE_CONFIG_OFFSITE_NO_CHECK_BUCKET=false rclone mkdir offsite:backups

age-keygen -o /tmp/key.txt 2>/dev/null
age-keygen -y /tmp/key.txt > "$AGE_RECIPIENTS_FILE"
age-keygen -o /tmp/wrong-key.txt 2>/dev/null

q() { psql -qAt -U app -d "${2:-app}" -c "$1"; }
q "CREATE TABLE items (id int PRIMARY KEY, payload text NOT NULL);
   INSERT INTO items SELECT g, md5(g::text) FROM generate_series(1, 50000) g;"
sum_items() { q "SELECT md5(string_agg(id || ':' || payload, ',' ORDER BY id)) FROM items" "${1:-app}"; }
orig="$(sum_items)"

# Expired remote object: must be pruned by the next successful run.
echo stale > /tmp/app_20200101T000000Z.dump.age
touch -d '2020-01-01' /tmp/app_20200101T000000Z.dump.age
rclone copyto /tmp/app_20200101T000000Z.dump.age "$REMOTE_PATH/app_20200101T000000Z.dump.age"
# Unrelated object under the same prefix: must survive pruning (include filter).
touch -d '2020-01-01' /tmp/README.txt && rclone copyto /tmp/README.txt "$REMOTE_PATH/README.txt"

# 1. Backup
check "backup exits 0" bash /opt/scripts/pg-backup.sh
latest="$(rclone lsf --files-only --include 'app_*.dump.age' "$REMOTE_PATH" | sort | tail -1)"
check "remote archive uploaded" test -n "$latest"
check "remote sha256 uploaded" rclone lsf "$REMOTE_PATH/$latest.sha256"
check "expired archive pruned" bash -c "! rclone lsf '$REMOTE_PATH' | grep -q 20200101"
check "non-backup object kept" bash -c "rclone lsf '$REMOTE_PATH' | grep -qx README.txt"
check "no plaintext dump on disk" bash -c "! grep -rl PGDMP '$BACKUP_DIR'"
check "archive is age-encrypted" bash -c "head -c 21 '$BACKUP_DIR/$latest' | grep -q age-encryption.org/v1"
check "heartbeat /start sent" grep -qx /ping/start /tmp/hb.log
check "heartbeat success sent" grep -qx /ping /tmp/hb.log

# 2. Local retention (LOCAL_KEEP=2) after 3 runs
sleep 1.1; bash /opt/scripts/pg-backup.sh; sleep 1.1; bash /opt/scripts/pg-backup.sh
check "local retention keeps 2" test "$(find "$BACKUP_DIR" -maxdepth 1 -name 'app_*.dump.age' | wc -l)" -eq 2
check "remote keeps all 3 fresh" test "$(rclone lsf --include 'app_*.dump.age' "$REMOTE_PATH" | wc -l)" -eq 3

# 3. Disaster: wipe the table, restore in place
q "DROP TABLE items"
check "in-place restore without --yes refused" bash -c "! bash /opt/scripts/pg-restore.sh --latest --identity /tmp/key.txt --in-place 2>/dev/null"
check "wrong key refused" bash -c "! bash /opt/scripts/pg-restore.sh --latest --identity /tmp/wrong-key.txt --in-place --yes 2>/dev/null"
check "live db untouched after wrong key" test -z "$(q "SELECT 1 FROM pg_database WHERE datname LIKE 'app_incoming_%'")"
check "in-place restore exits 0" bash /opt/scripts/pg-restore.sh --latest --identity /tmp/key.txt --in-place --yes
check "restored data matches original checksum" test "$(sum_items)" = "$orig"
check "previous db kept as app_pre_restore_*" test -n "$(q "SELECT 1 FROM pg_database WHERE datname LIKE 'app_pre_restore_%'")"

# 4. Side-by-side restore + key never on server (--from-stdin)
age -d -i /tmp/key.txt "$(find "$BACKUP_DIR" -maxdepth 1 -name '*.dump.age' | sort | tail -1)" \
  | bash /opt/scripts/pg-restore.sh --from-stdin --target-db app_check >/dev/null
check "stdin restore matches checksum" test "$(sum_items app_check)" = "$orig"
check "existing target db refused" bash -c "! bash /opt/scripts/pg-restore.sh --latest --identity /tmp/key.txt --target-db app_check 2>/dev/null"

# 5. Tampered archive detected by checksum
rclone copyto "$REMOTE_PATH/$latest" /tmp/t.age && printf 'X' >> /tmp/t.age && rclone copyto /tmp/t.age "$REMOTE_PATH/$latest"
check "tampered archive refused" bash -c "! bash /opt/scripts/pg-restore.sh --object '$latest' --identity /tmp/key.txt --target-db app_t 2>/dev/null"

# 6. Failure path: unreachable S3 -> non-zero exit + /fail heartbeat, nothing pruned
: > /tmp/hb.log
check "backup fails when S3 is down" bash -c "! RCLONE_CONFIG_OFFSITE_ENDPOINT=http://127.0.0.1:1 bash /opt/scripts/pg-backup.sh 2>/dev/null"
check "heartbeat /fail sent" grep -qx /ping/fail /tmp/hb.log
check "no .partial left behind" bash -c "! ls '$BACKUP_DIR'/*.partial 2>/dev/null"

echo "== $pass passed, $fail failed"
[[ $fail -eq 0 ]]
