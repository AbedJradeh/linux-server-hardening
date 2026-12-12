#!/usr/bin/env bash
# Encrypted PostgreSQL backup: pg_dump -Fc | age -> local file -> S3 (rclone) -> verify -> prune -> heartbeat.
# Plaintext never touches disk: the dump is streamed straight into age with public-key recipients only.
set -Eeuo pipefail

ENV_FILE="${BACKUP_ENV_FILE:-/etc/pg-backup/backup.env}"
if [[ -z "${REMOTE_PATH:-}" && -r "$ENV_FILE" ]]; then
  # Manual runs: load the same settings systemd uses. Values must not contain spaces or '$'.
  set -a; # shellcheck disable=SC1090
  . "$ENV_FILE"; set +a
fi
export RCLONE_CONFIG="${RCLONE_CONFIG:-/dev/null}"

: "${BACKUP_DIR:?}" "${AGE_RECIPIENTS_FILE:?}" "${PG_DB:?}" "${PG_USER:?}" "${REMOTE_PATH:?}"
PG_MODE="${PG_MODE:-docker}"
RETENTION_DAYS="${RETENTION_DAYS:-30}"
LOCAL_KEEP="${LOCAL_KEEP:-3}"
REMOTE_PRUNE="${REMOTE_PRUNE:-true}"
HEARTBEAT_URL="${HEARTBEAT_URL:-}"
LOCK_FILE="${LOCK_FILE:-/run/lock/pg-backup.lock}"

log() { printf '%s pg-backup: %s\n' "$(date -u +%FT%TZ)" "$*" >&2; }

ping_hb() { # $1 = "" | /start | /fail ; $2 = optional body. Heartbeat failure never fails the backup.
  [[ -n "$HEARTBEAT_URL" ]] || return 0
  curl -fsS -m 10 --retry 3 -o /dev/null --data-raw "${2:-}" "${HEARTBEAT_URL%/}${1}" \
    || log "WARN heartbeat ${1:-/success} failed"
}

TMP_FILE=""
on_error() {
  local rc=$? line=$1
  log "FAILED at line $line (exit $rc)"
  [[ -n "$TMP_FILE" ]] && rm -f -- "$TMP_FILE"
  ping_hb /fail "pg-backup failed at line $line exit $rc on $(hostname)"
  exit "$rc"
}
trap 'on_error $LINENO' ERR

[[ "$RETENTION_DAYS" =~ ^[0-9]+$ && "$RETENTION_DAYS" -ge 1 ]] || { log "RETENTION_DAYS must be >= 1"; exit 2; }
[[ "$LOCAL_KEEP" =~ ^[0-9]+$ && "$LOCAL_KEEP" -ge 1 ]] || { log "LOCAL_KEEP must be >= 1"; exit 2; }
[[ -s "$AGE_RECIPIENTS_FILE" ]] || { log "no age recipients in $AGE_RECIPIENTS_FILE"; exit 2; }

exec 9>"$LOCK_FILE"
flock -n 9 || { log "another backup is running"; exit 75; }

ping_hb /start

dump() {
  case "$PG_MODE" in
    docker) docker exec "${PG_CONTAINER:?}" pg_dump -U "$PG_USER" -d "$PG_DB" -Fc -Z 6 ;;
    host)   pg_dump -U "$PG_USER" -d "$PG_DB" -Fc -Z 6 ;;
    *)      log "bad PG_MODE=$PG_MODE"; return 2 ;;
  esac
}

umask 077
mkdir -p -- "$BACKUP_DIR"
ts="$(date -u +%Y%m%dT%H%M%SZ)"
name="${PG_DB}_${ts}.dump.age"
final="$BACKUP_DIR/$name"
TMP_FILE="$final.partial"

log "dumping $PG_DB ($PG_MODE) -> $name"
dump | age -R "$AGE_RECIPIENTS_FILE" -o "$TMP_FILE"

size=$(stat -c %s "$TMP_FILE")
# An age file with an empty payload is ~200 bytes; a real custom-format dump is far larger.
(( size > 512 )) || { log "encrypted dump suspiciously small ($size bytes)"; false; }
head -c 21 "$TMP_FILE" | grep -q '^age-encryption.org/v1' || { log "output is not an age file"; false; }

mv -- "$TMP_FILE" "$final"; TMP_FILE=""
( cd "$BACKUP_DIR" && sha256sum -- "$name" > "$name.sha256" )

log "uploading $size bytes to $REMOTE_PATH"
rclone copyto --retries 5 --low-level-retries 10 -- "$final" "$REMOTE_PATH/$name"
rclone copyto --retries 5 -- "$final.sha256" "$REMOTE_PATH/$name.sha256"

remote_size=$(rclone lsjson --files-only -- "$REMOTE_PATH/$name" | grep -o '"Size":[0-9]*' | cut -d: -f2)
[[ "$remote_size" == "$size" ]] || { log "remote size mismatch: local=$size remote=${remote_size:-missing}"; false; }

# Local retention: keep the newest LOCAL_KEEP archives (names sort by UTC timestamp).
mapfile -t old < <(find "$BACKUP_DIR" -maxdepth 1 -name "${PG_DB}_*.dump.age" -printf '%f\n' | sort -r | tail -n +"$((LOCAL_KEEP + 1))")
for f in "${old[@]}"; do rm -f -- "$BACKUP_DIR/$f" "$BACKUP_DIR/$f.sha256"; done

# Remote retention. Runs only after this run's upload is verified, so a failing backup never prunes.
if [[ "$REMOTE_PRUNE" == "true" ]]; then
  rclone delete --min-age "${RETENTION_DAYS}d" --include "${PG_DB}_*.dump.age" --include "${PG_DB}_*.dump.age.sha256" -- "$REMOTE_PATH"
fi

log "ok $name ($size bytes)"
ping_hb "" "ok $name $size bytes"
