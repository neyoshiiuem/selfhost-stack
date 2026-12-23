#!/usr/bin/env bash
# Roll out a new app image with no dropped requests in the common case.
#
#   scripts/deploy.sh <image-tag>        e.g. scripts/deploy.sh sha-3f2c1ab
#
# Steps:
#   1. pull the new image, make sure postgres/redis are up
#   2. optional pre-deploy database backup (SKIP_BACKUP=1 to skip)
#   3. run migrations with the NEW image (one-off container)
#   4. start one NEW app container next to the old one (scale app=2)
#   5. wait for it to be healthy and ready; nginx starts sending it traffic
#   6. drain and remove the OLD container
#   7. on any failure in 4-6: remove the new container, restore the previous
#      tag in .env, leave the old container serving
#
# Migrations must be backward compatible with the previous release (add
# columns/tables, never drop or rename in the same release), because old and
# new code run side by side for a short time and a rollback does not undo
# schema changes.
set -euo pipefail

readonly SERVICE=app
readonly HEALTH_TIMEOUT="${HEALTH_TIMEOUT:-90}"

cd "$(dirname "${BASH_SOURCE[0]}")/.."

log() { printf '%s [deploy] %s\n' "$(date -u +%FT%TZ)" "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

usage() {
  sed -n '2,4p' "$0" | sed 's/^# \{0,1\}//'
  exit 2
}

[[ $# -eq 1 && $1 != -h && $1 != --help ]] || usage
NEW_TAG=$1
[[ $NEW_TAG =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$ ]] || die "invalid image tag: $NEW_TAG"
[[ -f .env ]] || die ".env not found (copy .env.example)"

compose() { docker compose "$@"; }

# Read one KEY=value from .env without sourcing it (values may contain $).
env_get() { grep -E "^$1=" .env | tail -n1 | cut -d= -f2-; }

env_set() {
  local key=$1 value=$2 tmp
  tmp=$(mktemp .env.XXXXXX)
  if grep -qE "^${key}=" .env; then
    awk -v k="$key" -v v="$value" 'BEGIN{FS=OFS="="} $1==k {print k "=" v; next} {print}' .env >"$tmp"
  else
    cat .env >"$tmp"
    printf '%s=%s\n' "$key" "$value" >>"$tmp"
  fi
  chmod --reference=.env "$tmp" 2>/dev/null || chmod 600 "$tmp"
  mv "$tmp" .env
}

app_containers() { compose ps -q "$SERVICE"; }

container_health() {
  docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$1" 2>/dev/null || echo missing
}

wait_healthy() {
  local id=$1 deadline=$((SECONDS + HEALTH_TIMEOUT)) status
  while ((SECONDS < deadline)); do
    status=$(container_health "$id")
    case $status in
      healthy)
        # Liveness passed; also require dependencies reachable before traffic.
        if docker exec "$id" /app healthcheck /readyz >/dev/null 2>&1; then
          return 0
        fi
        ;;
      unhealthy | exited | dead | missing)
        log "container ${id:0:12} is $status"
        return 1
        ;;
    esac
    sleep 2
  done
  log "timed out after ${HEALTH_TIMEOUT}s waiting for ${id:0:12}"
  return 1
}

APP_IMAGE=$(env_get APP_IMAGE)
[[ -n $APP_IMAGE ]] || die "APP_IMAGE is not set in .env"
PREV_TAG=$(env_get APP_TAG)
PREV_TAG=${PREV_TAG:-latest}

# Serialize deploys: a second run waits up to 10 minutes for the lock.
exec 9>.deploy.lock
flock -w 600 9 || die "another deploy is still running"

log "deploying ${APP_IMAGE}:${NEW_TAG} (current: ${PREV_TAG})"

docker pull "${APP_IMAGE}:${NEW_TAG}"

# Migrations and the backup need the database; this is a no-op when the data
# services are already running and healthy.
compose up -d --wait postgres redis

if [[ ${SKIP_BACKUP:-0} != 1 ]]; then
  log "pre-deploy backup"
  scripts/backup-postgres.sh
fi

# Switch .env to the new tag; every compose call below then uses it.
env_set APP_TAG "$NEW_TAG"

rollback_env() {
  log "restoring APP_TAG=${PREV_TAG} in .env"
  env_set APP_TAG "$PREV_TAG"
}

log "running migrations"
if ! compose run --rm --no-deps "$SERVICE" migrate; then
  rollback_env
  die "migrations failed; old release untouched"
fi

mapfile -t OLD_IDS < <(app_containers)
if ((${#OLD_IDS[@]} == 0)); then
  # First deploy, nothing to roll: just start the stack.
  log "no running app container; starting stack"
  compose up -d --wait
  log "done"
  exit 0
fi
((${#OLD_IDS[@]} == 1)) || die "expected 1 running app container, found ${#OLD_IDS[@]}; fix manually"
OLD_ID=${OLD_IDS[0]}

log "starting new container next to ${OLD_ID:0:12}"
compose up -d --no-deps --no-recreate --scale "${SERVICE}=2" "$SERVICE"

NEW_ID=""
for id in $(app_containers); do
  [[ $id == "$OLD_ID" ]] || NEW_ID=$id
done
if [[ -z $NEW_ID ]]; then
  rollback_env
  die "new container did not start"
fi

if ! wait_healthy "$NEW_ID"; then
  log "new container failed health checks; last log lines:"
  docker logs --tail 30 "$NEW_ID" >&2 || true
  docker rm -f "$NEW_ID" >/dev/null
  rollback_env
  die "rolled back; ${PREV_TAG} is still serving"
fi

log "new container ${NEW_ID:0:12} healthy; retiring ${OLD_ID:0:12}"
# nginx re-resolves the service name every 5s (see nginx.conf), so give it a
# moment to add the new replica, then stop the old one gracefully (SIGTERM,
# in-flight requests drain; nginx retries refused connections on the new one).
sleep 6
docker stop --time 25 "$OLD_ID" >/dev/null
docker rm "$OLD_ID" >/dev/null
compose up -d --no-deps --no-recreate --scale "${SERVICE}=1" "$SERVICE"
compose exec -T nginx nginx -s reload >/dev/null 2>&1 || true

docker image prune -f --filter "until=168h" >/dev/null || true
log "deployed ${APP_IMAGE}:${NEW_TAG}"
