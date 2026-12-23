# selfhost-stack

A deployment template for running a web app on one VPS with Docker Compose:
Nginx with Let's Encrypt in front, a small Go service, PostgreSQL and Redis
behind it, an optional Prometheus/Grafana profile, server hardening and
operations scripts, and GitHub Actions for CI and deploys.

It is meant for a workload that fits on one machine: one host to patch, one
compose file, no orchestrator. The parts are kept small enough to read in
one sitting.

> **Status:** linted, unit-tested and statically validated. The full stack
> has **not** been run end to end yet (no Docker on the machine it was written
> on). See [What has been tested](#what-has-been-tested-and-what-has-not).

## Architecture

```mermaid
flowchart LR
    user((Internet)) -->|":80 / :443"| nginx

    subgraph host["VPS (Ubuntu 24.04, UFW: 22, 80, 443)"]
        subgraph edge["edge network"]
            nginx["nginx<br/>TLS, redirect, headers,<br/>gzip, rate limit"]
            certbot["certbot<br/>renew every 12h"]
        end
        subgraph app_net["app_net (internal)"]
            app["app (Go)<br/>/healthz /readyz /metrics"]
        end
        subgraph data["data (internal)"]
            pg[(PostgreSQL 17)]
            redis[(Redis 7)]
        end
        subgraph mon["monitoring (internal, optional profile)"]
            prom[Prometheus] --> ne[node-exporter]
            prom --> cad[cAdvisor]
            graf[Grafana] --> prom
        end
        nginx --> app
        app --> pg
        app --> redis
        prom -.scrape.-> app
        certbot -. "webroot + cert volume" .- nginx
    end

    admin((You)) -->|"ssh -L 3000"| graf
```

Only nginx publishes ports to the internet. Networks marked `internal` have no
route out of the host, so PostgreSQL and Redis can't be reached from outside
and can't make outbound connections either. Grafana is bound to `127.0.0.1`
and reached through an SSH tunnel.

## Layout

```
app/                    example Go service, its tests, Dockerfile, SQL migrations
compose.yaml            the stack (core services + "monitoring" profile)
.env.example            every setting the stack reads; copy to .env
nginx/                  nginx.conf, site template, TLS/header/proxy snippets
monitoring/             Prometheus scrape config, Grafana datasource + dashboard
scripts/
  bootstrap-server.sh   harden a fresh Ubuntu server (idempotent, --dry-run)
  init-tls.sh           one-time Let's Encrypt bootstrap
  deploy.sh             migrate + rolling restart with health gate and rollback
  backup-postgres.sh    pg_dump | gzip, rotation, optional rclone/S3 upload
  restore-postgres.sh   restore a dump (local file, rclone remote or s3://)
  certbot-deploy-hook.sh, placeholder-cert.py   helpers used by certbot
.github/workflows/      ci.yml (lint, validate, test) and deploy.yml (GHCR + SSH)
Makefile                `make help` lists the tasks
```

## What each piece does, and why

**app** is a stand-in for your real service. It is small but has the
properties the rest of the stack relies on:

- `/healthz` is liveness and checks nothing external, so a database outage
  doesn't make Docker restart a working process.
- `/readyz` checks PostgreSQL and Redis. `deploy.sh` waits for it before
  sending traffic to a new container.
- `/metrics` is in Prometheus text format. Nginx returns 404 for it publicly.
- `app migrate` applies the embedded SQL migrations under a Postgres advisory
  lock, so two deploys can't migrate at the same time.
- It handles SIGTERM by draining in-flight requests (`stop_grace_period: 25s`).
- The image is `distroless/static`, runs as UID 65532, and has no shell. The
  binary is its own healthcheck (`app healthcheck`) because there is no curl.

**nginx** (`nginx-unprivileged`, UID 101) terminates TLS (Mozilla
"intermediate" settings), redirects HTTP to HTTPS, sets HSTS and other security
headers, gzips text responses, and limits each IP to 10 req/s (burst 40) and 50
concurrent connections. The upstream sends `Upgrade`/`Connection` headers only
when the client asks, so WebSockets work and plain requests keep keepalive. It
uses Docker's DNS with a 5 s TTL and `server ... resolve`, which is how a second
app replica joins during a deploy. TLS handshakes for unknown hostnames are
rejected.

**certbot** renews every 12 h using the webroot that nginx serves on port 80. A
deploy hook copies renewed certificates into a volume that nginx can read, and
nginx reloads every 6 h to pick them up. Like cAdvisor, certbot runs as root,
because it needs to own `/etc/letsencrypt`.

**PostgreSQL / Redis** run as their image's own non-root users, on the
`data` network only. Redis requires a password, keeps an append-only file, and
evicts with LRU at 96 MB.

**Every service** has a restart policy, CPU and memory limits, and rotating
JSON logs. Most also have a healthcheck (certbot, which only sleeps and
renews, does not). Services where it works also set `no-new-privileges` and
`cap_drop: ALL`. The app's root filesystem is read-only.

**Monitoring profile** (`--profile monitoring`): Prometheus keeps 15 days or
2 GB of data and scrapes the app through DNS service discovery, so both
replicas are scraped during a deploy. It also scrapes node-exporter and
cAdvisor. Grafana gets its datasource and a "Selfhost overview" dashboard
(host CPU, memory and disk, app request rate, per-container CPU and memory)
from provisioning files.

## Deploy on a fresh Ubuntu 24.04 VPS

You need a VPS, a domain whose A record points at it, and an SSH key.

**1. Harden the server.** As root, copy the bootstrap script and your public
key to the server, preview the changes, then apply them:

```bash
scp scripts/bootstrap-server.sh ~/.ssh/id_ed25519.pub root@SERVER:/root/
ssh root@SERVER
bash bootstrap-server.sh --pubkey-file id_ed25519.pub --dry-run
bash bootstrap-server.sh --pubkey-file id_ed25519.pub     # add --ssh-port 2222 if wanted
```

This creates the `deploy` user (in the `sudo` and `docker` groups) and asks for
its sudo password. It enables UFW (deny incoming; allow 80 and 443;
rate-limited SSH), a fail2ban sshd jail, and unattended security upgrades. It
turns off root login and password login, and installs Docker Engine with the
compose plugin. **Before you close the root session, open a new terminal and
check that `ssh deploy@SERVER` works.**

**2. Get the code and configure it.** As `deploy`:

```bash
cd /opt/selfhost
git clone https://github.com/neyoshiiuem/selfhost-stack.git .
cp .env.example .env && chmod 600 .env
openssl rand -hex 32   # run once per secret
nano .env              # DOMAIN, LETSENCRYPT_EMAIL, APP_IMAGE, all passwords
```

If the GHCR package is private, log in once with a token that has only
`read:packages`: `echo TOKEN | docker login ghcr.io -u USER --password-stdin`.

**3. Get a certificate and start.**

```bash
scripts/init-tls.sh --staging   # optional dry run against Let's Encrypt staging
docker compose run --rm --entrypoint sh certbot -c 'rm -f /tls/*.pem'   # only after --staging
scripts/init-tls.sh             # real certificate
make deploy TAG=latest          # migrate and start the app
curl -fsS https://YOUR_DOMAIN/healthz
```

`init-tls.sh` writes a short-lived self-signed certificate so nginx can start,
starts nginx, gets the real certificate over HTTP-01, installs it, and reloads
nginx. You can run it again safely.

**4. Optional: monitoring.**

```bash
docker compose --profile monitoring up -d --wait
ssh -L 3000:127.0.0.1:3000 deploy@SERVER     # then open http://localhost:3000
```

**5. Backups.** See the runbook below. Add the cron line, set `BACKUP_REMOTE`,
and do a test restore.

### Continuous deployment

`deploy.yml` runs after CI passes on `main` (or when started by hand). It builds
the image and pushes it to `ghcr.io/<owner>/<repo>/app:sha-<commit>`. Then it
connects to the server over SSH, checks out the same commit, and runs
`scripts/deploy.sh sha-<commit>`. Create a `production` environment under
Settings → Environments and add required reviewers there if deploys should
need approval.

Deploys are off until you set the repository variable `DEPLOY_ENABLED` to
`true`, so a fork or a repo without a server doesn't fail every CI run.

| Name | Kind | Value |
|---|---|---|
| `DEPLOY_ENABLED` | variable | `true` to turn deploys on |
| `SSH_HOST` | secret | server hostname or IP |
| `SSH_USER` | secret | `deploy` |
| `SSH_PRIVATE_KEY` | secret | a key used only by CI, authorized for `deploy` |
| `SSH_KNOWN_HOSTS` | secret | `ssh-keyscan -p PORT HOST`, checked against the real fingerprint |
| `SSH_PORT` | variable (optional) | default `22` |
| `DEPLOY_PATH` | variable (optional) | default `/opt/selfhost` |

`GITHUB_TOKEN` is used to push to GHCR, so no registry secret is needed.

### How `deploy.sh` rolls out a release

1. Pull the image. Start postgres/redis if they are not running. Take a backup
   (skip it with `SKIP_BACKUP=1`).
2. Write the new `APP_TAG` to `.env` and run `app migrate` in a one-off
   container. If the migration fails, restore the old tag and stop. The old
   release keeps serving.
3. Scale `app` to 2. The new container starts next to the old one.
4. Wait for the new container's Docker health status to be `healthy`, and for
   `/readyz` to pass, with a 90 s limit. If either fails, print its logs,
   remove it, and put the old tag back in `.env`. The old container never
   stopped.
5. Wait for nginx's DNS TTL so the new container is in rotation. Then send
   SIGTERM to the old container (it drains for 25 s) and scale back to 1.

Requests that hit the old container while it shuts down are retried on the
other one (`proxy_next_upstream`). That is why this is described as
"zero-downtime-ish": non-idempotent requests (POST) aren't retried, so one
can fail in that short window. Old and new code run side by side, and a
rollback does not undo migrations. Migrations therefore have to be
**backward compatible**: add things in one release, remove them in a later
one.

## Backup and restore runbook

**Backups.** `scripts/backup-postgres.sh` runs `pg_dump --clean --if-exists`
inside the postgres container, so the host needs no Postgres client. It gzips
the output, checks that the archive is valid and ends with pg_dump's
completion marker, and writes it to `BACKUP_DIR` with mode 600. Dumps older
than `BACKUP_RETENTION_DAYS` are deleted, but the newest `BACKUP_KEEP_MIN` are
always kept. If `BACKUP_REMOTE` is set, the dump is also uploaded:

- `remote:path` uses **rclone**. Run `rclone config` as `deploy` first.
- `s3://bucket/prefix` uses the **aws cli**. Set `BACKUP_S3_ENDPOINT` for
  MinIO, Cloudflare R2, Backblaze B2 S3 and similar.

Use upload-only credentials if you can, and expire old remote copies with a
bucket lifecycle rule. That way a compromised server can't delete your
backups.

```cron
# crontab -e   (as deploy)
17 3 * * * /opt/selfhost/scripts/backup-postgres.sh >> /var/backups/selfhost/backup.log 2>&1
```

**Restore** (it replaces the current database contents):

```bash
ls -lt /var/backups/selfhost/                       # pick a dump
scripts/restore-postgres.sh /var/backups/selfhost/postgres-20260101T031700Z.sql.gz
# or straight from remote storage:
scripts/restore-postgres.sh b2:my-bucket/selfhost/postgres-20260101T031700Z.sql.gz
scripts/restore-postgres.sh s3://my-bucket/selfhost/postgres-20260101T031700Z.sql.gz
```

The script checks the gzip file and asks you to type `restore` (`--yes` skips
the prompt). It stops the app and loads the dump with `psql
--single-transaction -v ON_ERROR_STOP=1`, so a failed restore changes nothing.
Then it starts the app again, whether the restore succeeded or not.

**Practise it.** Restore into a scratch VPS or a local copy of the stack once a
quarter, and after any change to the backup setup. A backup that has never
been restored hasn't been tested.

**Losing the whole server:** run steps 1–3 of the deploy guide on a new VPS,
restore the latest remote dump, and move DNS to the new server.

## Security notes

- **Exposed to the internet:** SSH (key only, fail2ban, UFW rate limit) and
  80/443 (nginx). Nothing else is published. Docker-published ports skip UFW,
  so don't add `ports:` to postgres, redis or the app.
- **Secrets** live only in `.env` (mode 600, gitignored). The compose file
  refuses to start if a required value is missing (`${VAR:?}`). If you want
  them off the filesystem, Docker secrets or sops are the next step.
- **Containers:** most run as non-root with `no-new-privileges` and all
  capabilities dropped. Three exceptions are noted in `compose.yaml`: certbot
  (root, to own `/etc/letsencrypt`), cAdvisor (privileged, to read cgroups),
  and node-exporter (read-only access to the host filesystem).
- **`docker` group membership is root-equivalent.** The `deploy` user has it,
  so protect that user's SSH key as you would root's. Use a separate key for
  CI so you can revoke it on its own.
- **CI host-key checking is on:** `SSH_KNOWN_HOSTS` is pinned, so a
  man-in-the-middle can't capture the deploy key.
- **Headers:** the CSP is strict (`default-src 'none'`) because the example
  serves JSON. Loosen it for an HTML app. HSTS has no `preload`; add it only
  when every subdomain serves HTTPS.
- **Updates:** unattended-upgrades installs security patches and reboots at
  04:30 if needed, and restart policies bring the stack back. Container images
  are pinned to minor versions and need bumping by hand (Renovate or
  Dependabot can do it).

## What has been tested, and what has not

Written and checked on macOS **without Docker**. Everything below was run
locally; anything not listed was not.

| Check | Result |
|---|---|
| `go vet`, `gofmt -l`, `go test -race` (Go 1.26) for the app (handlers, readiness failures, migration loading/ordering/validation) | pass |
| `shellcheck -x -S style scripts/*.sh` (0.12.0) | clean |
| `hadolint app/Dockerfile` (2.17.0) | clean |
| `actionlint` on both workflows (1.7.12) | clean |
| YAML parse of compose, workflows, Prometheus, Grafana provisioning (PyYAML) | pass |
| `compose.yaml` against the official compose-spec JSON schema (`check-jsonschema`) | pass |
| Custom checks: networks, volumes and bind mounts exist; every service has restart and limits; DB/Redis/app publish no ports and sit on internal networks only; every `${VAR}` is in `.env.example` | pass |
| `nginx -t` (nginx 1.31.11, Homebrew) on the template rendered with `envsubst`, with paths rewritten to a local prefix and a temporary self-signed cert. It caught an upstream `zone` that was too small, now fixed | pass |
| `promtool check config` (3.17.0) on `prometheus.yml`; every dashboard PromQL expression parsed with `promtool promql format` | pass |
| `backup-postgres.sh` with a stub `docker`: dump written, gzip checked, rotation keeps `KEEP_MIN`, truncated dump rejected | pass |
| `deploy.sh` with a stateful stub `docker`: success path, unhealthy container → rollback (exit 1, old tag back in `.env`, old container kept), failed migration → abort, invalid tag rejected | pass |
| `restore-postgres.sh` with a stub: refuses without a TTY or `--yes`; stop → psql → start order | pass |
| `bootstrap-server.sh --dry-run` on macOS: full plan printed, nothing changed; bad flags and non-root runs rejected | pass |
| `placeholder-cert.py`: writes a valid cert and key (checked with `openssl`); a second run leaves them alone | pass |

The scripts were run with bash 5.3. macOS's built-in bash 3.2 is not
supported (`mapfile`), which doesn't matter on Ubuntu.

**Not tested:**

- `docker compose config`, image builds, and the stack actually running.
  CI runs `docker compose config`, `nginx -t` and `promtool` inside the real
  images and builds the app image, but CI has not run yet because the repo
  has not been pushed.
- A real deploy, rollback or restore against live containers and a real
  PostgreSQL. The `migrate` SQL path is not covered by the unit tests.
- Real TLS issuance with Let's Encrypt, renewal, and the deploy hook.
- `bootstrap-server.sh` on an actual Ubuntu 24.04 host (only `--dry-run` on
  macOS has been run).
- Uploads to S3 or rclone remotes.
- The Grafana dashboard rendering with real data.
- The GitHub Actions workflows themselves (only linted).

## License

[MIT](LICENSE)
