#!/usr/bin/env bash
# Restore an encrypted PostgreSQL backup produced by pg-backup.sh.
#
#   pg-restore.sh --list
#   pg-restore.sh --latest --identity /root/restore-key.txt                 # into a NEW db <db>_restore_<ts>
#   pg-restore.sh --object app_20261210T031500Z.dump.age --identity KEY --target-db app_check
#   pg-restore.sh --latest --identity KEY --in-place --yes                   # replace the live db
#   age -d -i key.txt app_X.dump.age | ssh host sudo pg-restore.sh --from-stdin --target-db app_check
#     (--from-stdin reads an already DECRYPTED dump, so the private key never touches the server)
set -Eeuo pipefail

ENV_FILE="${BACKUP_ENV_FILE:-/etc/pg-backup/backup.env}"
if [[ -z "${REMOTE_PATH:-}" && -r "$ENV_FILE" ]]; then
  set -a; # shellcheck disable=SC1090
  . "$ENV_FILE"; set +a
fi
export RCLONE_CONFIG="${RCLONE_CONFIG:-/dev/null}"
: "${PG_DB:?}" "${PG_USER:?}"
PG_MODE="${PG_MODE:-docker}"

usage() { sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-2}"; }
log() { printf '%s pg-restore: %s\n' "$(date -u +%FT%TZ)" "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

mode="" object="" identity="" target="" in_place=false yes=false from_stdin=false
while (( $# )); do
  case "$1" in
    --list) mode=list ;;
    --latest) mode=latest ;;
    --object) mode=object; object="${2:?--object needs a name}"; shift ;;
    --identity) identity="${2:?--identity needs a file}"; shift ;;
    --target-db) target="${2:?--target-db needs a name}"; shift ;;
    --in-place) in_place=true ;;
    --from-stdin) from_stdin=true ;;
    --yes) yes=true ;;
    -h|--help) usage 0 ;;
    *) log "unknown argument: $1"; usage ;;
  esac
  shift
done

psql_c() { # run SQL against the maintenance db
  case "$PG_MODE" in
    docker) docker exec -i "${PG_CONTAINER:?}" psql -v ON_ERROR_STOP=1 -qAt -U "$PG_USER" -d postgres "$@" ;;
    host)   psql -v ON_ERROR_STOP=1 -qAt -U "$PG_USER" -d postgres "$@" ;;
  esac
}
pg_restore_stdin() { # $1 = target db, dump on stdin
  case "$PG_MODE" in
    docker) docker exec -i "${PG_CONTAINER:?}" pg_restore -U "$PG_USER" -d "$1" --no-owner --exit-on-error ;;
    host)   pg_restore -U "$PG_USER" -d "$1" --no-owner --exit-on-error ;;
  esac
}

if [[ "$mode" == list ]]; then
  : "${REMOTE_PATH:?}"
  rclone lsf --files-only --include "${PG_DB}_*.dump.age" -- "$REMOTE_PATH" | sort
  exit 0
fi

if $from_stdin; then
  [[ -z "$mode" ]] || die "--from-stdin cannot be combined with --latest/--object"
else
  [[ "$mode" == latest || "$mode" == object ]] || usage
  [[ -n "$identity" && -r "$identity" ]] || die "--identity must point to a readable age private key file"
  : "${REMOTE_PATH:?}"
fi

if $in_place; then
  [[ -z "$target" || "$target" == "$PG_DB" ]] || die "--in-place restores into $PG_DB; do not pass another --target-db"
  $yes || die "--in-place drops and recreates $PG_DB; add --yes to confirm"
  target="$PG_DB"
fi
target="${target:-${PG_DB}_restore_$(date -u +%Y%m%dT%H%M%SZ)}"
[[ "$target" =~ ^[a-zA-Z_][a-zA-Z0-9_]{0,62}$ ]] || die "invalid target db name: $target"
if [[ "$target" == "$PG_DB" ]] && ! $in_place; then die "target is the live db; use --in-place --yes"; fi

work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
dump_src=""

if ! $from_stdin; then
  if [[ "$mode" == latest ]]; then
    object="$(rclone lsf --files-only --include "${PG_DB}_*.dump.age" -- "$REMOTE_PATH" | sort | tail -n 1)"
    [[ -n "$object" ]] || die "no backups found under $REMOTE_PATH"
  fi
  [[ "$object" =~ ^[A-Za-z0-9_.-]+\.dump\.age$ ]] || die "invalid object name: $object"
  log "downloading $object"
  rclone copyto --retries 5 -- "$REMOTE_PATH/$object" "$work/$object"
  if rclone copyto -- "$REMOTE_PATH/$object.sha256" "$work/$object.sha256" 2>/dev/null; then
    ( cd "$work" && sha256sum -c --quiet -- "$object.sha256" ) || die "checksum mismatch for $object"
    log "checksum ok"
  else
    log "WARN no .sha256 next to $object; skipping checksum"
  fi
  dump_src="$work/$object"
fi

# Decrypt into a private temp file first, so a wrong key fails BEFORE the live db is dropped.
plain="$work/dump.pgc"
if $from_stdin; then
  cat > "$plain"
else
  age -d -i "$identity" -o "$plain" -- "$dump_src" || die "decryption failed (wrong key?)"
fi
[[ -s "$plain" ]] || die "decrypted dump is empty"
head -c 5 "$plain" | grep -q '^PGDMP' || die "input is not a pg_dump custom-format archive"

# In-place never drops the live db: restore into a scratch db, then swap names. The previous live db is
# kept as <db>_pre_restore_<ts> so a bad restore is one rename away from being undone.
stamp="$(date -u +%Y%m%dT%H%M%SZ)"
restore_db="$target"
$in_place && restore_db="${PG_DB}_incoming_${stamp}"

exists="$(psql_c -c "SELECT 1 FROM pg_database WHERE datname = '$restore_db';")"
[[ -z "$exists" ]] || die "database $restore_db already exists; pick another --target-db"
psql_c -c "CREATE DATABASE \"$restore_db\" OWNER \"$PG_USER\";"

log "restoring into $restore_db"
if ! pg_restore_stdin "$restore_db" < "$plain"; then
  psql_c -c "DROP DATABASE IF EXISTS \"$restore_db\";" || true
  die "pg_restore failed; scratch db removed, live db untouched"
fi

if $in_place; then
  old="${PG_DB}_pre_restore_${stamp}"
  log "swapping: $PG_DB -> $old, $restore_db -> $PG_DB"
  psql_c <<SQL
SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname IN ('$PG_DB', '$restore_db') AND pid <> pg_backend_pid();
ALTER DATABASE "$PG_DB" RENAME TO "$old";
ALTER DATABASE "$restore_db" RENAME TO "$PG_DB";
SQL
  log "previous live db kept as $old (drop it once the app is verified)"
fi

tables="$(case "$PG_MODE" in
  docker) docker exec -i "$PG_CONTAINER" psql -qAt -U "$PG_USER" -d "$target" -c "SELECT count(*) FROM information_schema.tables WHERE table_schema NOT IN ('pg_catalog','information_schema');" ;;
  host)   psql -qAt -U "$PG_USER" -d "$target" -c "SELECT count(*) FROM information_schema.tables WHERE table_schema NOT IN ('pg_catalog','information_schema');" ;;
esac)"
log "done: $target has $tables user tables"
echo "$target"
