#!/usr/bin/env bash
# Restore a dump produced by backup-postgres.sh into the running database.
#
#   scripts/restore-postgres.sh <dump.sql.gz | rclone-remote:path | s3://...> [--yes]
#
# The app is stopped during the restore so nothing writes to the database
# halfway through, and is started again afterwards. The dump was taken with
# --clean --if-exists, so existing objects are dropped and recreated. The
# whole restore runs in one transaction: on error nothing is changed.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

log() { printf '%s [restore] %s\n' "$(date -u +%FT%TZ)" "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

src=${1:-}
confirm=${2:-}
[[ -n $src && $src != -h && $src != --help ]] || { sed -n '2,4p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }

tmpdir=$(mktemp -d)
trap 'rm -rf "$tmpdir"' EXIT

env_get() {
  if [[ -f .env ]]; then
    grep -E "^$1=" .env | tail -n1 | cut -d= -f2- || true
  fi
}

if [[ -f $src ]]; then
  dump=$src
elif [[ $src == s3://* ]]; then
  command -v aws >/dev/null || die "aws cli not installed"
  aws_args=()
  endpoint=${BACKUP_S3_ENDPOINT:-$(env_get BACKUP_S3_ENDPOINT)}
  [[ -n $endpoint ]] && aws_args+=(--endpoint-url "$endpoint")
  dump="$tmpdir/$(basename "$src")"
  log "downloading $src"
  aws "${aws_args[@]}" s3 cp --only-show-errors "$src" "$dump"
elif [[ $src == *:* ]]; then
  command -v rclone >/dev/null || die "rclone not installed"
  dump="$tmpdir/$(basename "$src")"
  log "downloading $src"
  rclone copyto "$src" "$dump"
else
  die "no such file: $src"
fi

gzip -t "$dump" || die "$dump is not a valid gzip file"

if [[ $confirm != --yes ]]; then
  [[ -t 0 ]] || die "refusing to restore non-interactively without --yes"
  read -r -p "This REPLACES the current database contents with $(basename "$dump"). Type 'restore' to continue: " answer
  [[ $answer == restore ]] || die "aborted"
fi

log "stopping app"
docker compose stop app

restart_app() { log "starting app"; docker compose up -d --no-deps app; }
trap 'rm -rf "$tmpdir"; restart_app' EXIT

log "restoring $(basename "$dump")"
gzip -dc "$dump" | docker compose exec -T postgres sh -c \
  'psql --username="$POSTGRES_USER" --dbname="$POSTGRES_DB" --quiet --no-psqlrc --set ON_ERROR_STOP=1 --single-transaction'

log "restore complete"
