#!/bin/sh
# Runs inside the certbot container after a certificate is issued or renewed.
# Copies the live cert into the shared "tls" volume, readable by the
# unprivileged nginx user (UID 101). nginx reloads it within 6 hours (see
# compose.yaml), or immediately via `make tls-reload`.
#
# POSIX sh, not bash: the certbot image is Alpine-based and has no bash.
set -eu

lineage=${RENEWED_LINEAGE:?certbot did not set RENEWED_LINEAGE}

umask 077
cp -L "$lineage/fullchain.pem" /tls/fullchain.pem.new
cp -L "$lineage/privkey.pem" /tls/privkey.pem.new
chown 101:101 /tls/fullchain.pem.new /tls/privkey.pem.new
mv /tls/fullchain.pem.new /tls/fullchain.pem
mv /tls/privkey.pem.new /tls/privkey.pem
echo "installed certificate from $lineage"
