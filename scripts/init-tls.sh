#!/usr/bin/env bash
# One-time Let's Encrypt bootstrap. Run on the server after .env is filled in
# and DNS for $DOMAIN points at it.
#
#   scripts/init-tls.sh [--staging]
#
# nginx refuses to start without a certificate, and certbot needs nginx to
# answer the HTTP-01 challenge. So:
#   1. put a short-lived self-signed cert into the shared tls volume
#   2. start the stack (nginx serves /.well-known/acme-challenge on port 80)
#   3. request the real certificate with certbot --webroot
#   4. copy it into place with the deploy hook and reload nginx
# Safe to re-run: an existing valid certificate is kept, not re-issued.
# Use --staging first to avoid Let's Encrypt rate limits while testing.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

log() { printf '%s [init-tls] %s\n' "$(date -u +%FT%TZ)" "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

staging=()
case ${1:-} in
  "") ;;
  --staging) staging=(--staging) ;;
  *) sed -n '2,5p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac

env_get() { grep -E "^$1=" .env | tail -n1 | cut -d= -f2-; }
[[ -f .env ]] || die ".env not found"
DOMAIN=$(env_get DOMAIN)
EMAIL=$(env_get LETSENCRYPT_EMAIL)
[[ -n $DOMAIN && $DOMAIN != app.example.com ]] || die "set DOMAIN in .env"
[[ -n $EMAIL && $EMAIL != ops@example.com ]] || die "set LETSENCRYPT_EMAIL in .env"

certbot_run() { docker compose run --rm --no-deps -T "$@"; }

log "ensuring a placeholder certificate exists"
certbot_run --entrypoint python3 certbot - <scripts/placeholder-cert.py

log "starting stack"
docker compose up -d --wait nginx

log "requesting certificate for $DOMAIN"
certbot_run --entrypoint certbot certbot certonly \
  --webroot -w /var/www/certbot \
  --cert-name "$DOMAIN" -d "$DOMAIN" \
  --email "$EMAIL" --agree-tos --no-eff-email \
  --non-interactive --keep-until-expiring \
  "${staging[@]}"

# Install unconditionally: covers the re-run case where certbot kept an
# existing cert and therefore did not call the deploy hook.
certbot_run -e RENEWED_LINEAGE="/etc/letsencrypt/live/$DOMAIN" \
  --entrypoint sh certbot /hooks/certbot-deploy-hook.sh

docker compose exec -T nginx nginx -s reload
log "done: https://$DOMAIN"
