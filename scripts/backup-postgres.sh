#!/usr/bin/env bash
# Dump the PostgreSQL database to a gzipped file, rotate old dumps, and
# optionally copy the dump to S3-compatible storage.
#
#   scripts/backup-postgres.sh
#
# Settings come from .env (see .env.example):
#   BACKUP_DIR             local directory for dumps (default /var/backups/selfhost)
#   BACKUP_RETENTION_DAYS  delete local dumps older than this (default 14)
#   BACKUP_KEEP_MIN        but always keep at least this many (default 3)
#   BACKUP_REMOTE          "remote:path" for rclone, or "s3://bucket/prefix" for
#                          the aws cli; empty = local only
#   BACKUP_S3_ENDPOINT     custom S3 endpoint URL for the aws cli (MinIO, R2, ...)
#
# Remote retention is left to the bucket's lifecycle rules on purpose: the
# server should not hold credentials that can delete old backups.
#
# Cron example (as the deploy user, daily at 03:17):
#   17 3 * * * /opt/selfhost/scripts/backup-postgres.sh >>/var/log/selfhost-backup.log 2>&1
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

log() { printf '%s [backup] %s\n' "$(date -u +%FT%TZ)" "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

env_get() {
  if [[ -f .env ]]; then
    grep -E "^$1=" .env | tail -n1 | cut -d= -f2- || true
  fi
}
setting() {
  # Environment wins over .env, .env wins over the default.
  local key=$1 default=$2 val
  val=${!key:-}
  [[ -n $val ]] || val=$(env_get "$key")
  printf '%s' "${val:-$default}"
}

BACKUP_DIR=$(setting BACKUP_DIR /var/backups/selfhost)
RETENTION_DAYS=$(setting BACKUP_RETENTION_DAYS 14)
KEEP_MIN=$(setting BACKUP_KEEP_MIN 3)
REMOTE=$(setting BACKUP_REMOTE "")
S3_ENDPOINT=$(setting BACKUP_S3_ENDPOINT "")

[[ $RETENTION_DAYS =~ ^[0-9]+$ ]] || die "BACKUP_RETENTION_DAYS must be a number"
[[ $KEEP_MIN =~ ^[0-9]+$ ]] || die "BACKUP_KEEP_MIN must be a number"

umask 077
mkdir -p "$BACKUP_DIR"

stamp=$(date -u +%Y%m%dT%H%M%SZ)
final="${BACKUP_DIR}/postgres-${stamp}.sql.gz"
partial="${final}.partial"
trap 'rm -f "$partial"' EXIT

log "dumping database to $final"
# pg_dump runs inside the postgres container, so no client is needed on the
# host and credentials never leave the container environment. --clean and
# --if-exists make the dump restorable over an existing database.
docker compose exec -T postgres sh -c \
  'pg_dump --username="$POSTGRES_USER" --dbname="$POSTGRES_DB" --clean --if-exists --no-owner --no-privileges' |
  gzip -6 >"$partial"

# pipefail already caught a failing pg_dump; also verify the archive and that
# pg_dump reached its end-of-dump trailer (guards against truncated output).
gzip -t "$partial" || die "gzip integrity check failed"
# (Recent pg_dump versions append a "\unrestrict" line after the trailer.)
trailer=$(gzip -dc "$partial" | tail -n 10)
[[ $trailer == *"PostgreSQL database dump complete"* ]] || die "dump is incomplete"
mv "$partial" "$final"
log "dump complete ($(du -h "$final" | cut -f1))"

if [[ -n $REMOTE ]]; then
  if [[ $REMOTE == s3://* ]]; then
    command -v aws >/dev/null || die "BACKUP_REMOTE is s3:// but the aws cli is not installed"
    aws_args=()
    [[ -n $S3_ENDPOINT ]] && aws_args+=(--endpoint-url "$S3_ENDPOINT")
    log "uploading to ${REMOTE%/}/ with aws cli"
    aws "${aws_args[@]}" s3 cp --only-show-errors "$final" "${REMOTE%/}/$(basename "$final")"
  else
    command -v rclone >/dev/null || die "BACKUP_REMOTE is set but rclone is not installed"
    log "uploading to ${REMOTE%/}/ with rclone"
    rclone copyto "$final" "${REMOTE%/}/$(basename "$final")"
  fi
fi

# Rotation: delete dumps older than RETENTION_DAYS, but never drop below
# KEEP_MIN files, so a stopped cron job doesn't silently erase every backup.
mapfile -t dumps < <(find "$BACKUP_DIR" -maxdepth 1 -type f -name 'postgres-*.sql.gz' | sort -r)
removed=0
for ((i = KEEP_MIN; i < ${#dumps[@]}; i++)); do
  if [[ -n $(find "${dumps[i]}" -mtime +"$RETENTION_DAYS") ]]; then
    rm -f -- "${dumps[i]}"
    removed=$((removed + 1))
  fi
done
log "rotation removed $removed old dump(s); $((${#dumps[@]} - removed)) kept"
