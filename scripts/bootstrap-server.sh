#!/usr/bin/env bash
# Harden a fresh Ubuntu 24.04 server and prepare it to run this stack.
# Idempotent: safe to run again; each step checks state before changing it.
#
#   sudo scripts/bootstrap-server.sh --pubkey-file ~/.ssh/id_ed25519.pub [options]
#
# Options:
#   --user NAME          deploy user to create (default: deploy)
#   --pubkey-file PATH   public key authorized for the deploy user (required
#                        unless the user already has an authorized_keys file)
#   --ssh-port PORT      SSH port (default: 22)
#   --no-docker          skip installing Docker Engine
#   --dry-run            print what would change, change nothing
#   -h, --help           show this help
#
# What it does:
#   - apt upgrade, install ufw, fail2ban, unattended-upgrades
#   - create the deploy user with your SSH key (sudo + docker group)
#   - firewall: deny incoming except SSH, 80, 443
#   - fail2ban jail for sshd
#   - automatic security updates
#   - SSH: keys only, no root login, no passwords
#   - Docker Engine + compose plugin from Docker's apt repository
#
# Keep your current SSH session open until you have confirmed you can log in
# as the deploy user in a second terminal.
set -euo pipefail

DEPLOY_USER=deploy
PUBKEY_FILE=""
SSH_PORT=22
INSTALL_DOCKER=1
DRY_RUN=0

log() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
skip() { printf '    ok: %s\n' "$*"; }
die() { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }
usage() { sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit "${1:-0}"; }

# run CMD...: execute, or only print it in dry-run mode.
run() {
  if ((DRY_RUN)); then
    printf '    would run:'
    printf ' %q' "$@"
    printf '\n'
  else
    "$@"
  fi
}

in_group() {
  local g
  for g in $(id -nG "$1" 2>/dev/null || true); do
    [[ $g == "$2" ]] && return 0
  done
  return 1
}

# write_file PATH MODE: write stdin to PATH only if the content differs.
# Returns 0 if the file changed (or would change), 1 if already up to date.
write_file() {
  local path=$1 mode=$2 tmp
  tmp=$(mktemp)
  cat >"$tmp"
  if [[ -f $path ]] && cmp -s "$tmp" "$path"; then
    rm -f "$tmp"
    skip "$path up to date"
    return 1
  fi
  if ((DRY_RUN)); then
    printf '    would write %s:\n' "$path"
    if [[ -f $path ]]; then diff -u "$path" "$tmp" | sed 's/^/      /' || true; else sed 's/^/      + /' "$tmp"; fi
    rm -f "$tmp"
  else
    install -m "$mode" -o root -g root "$tmp" "$path"
    rm -f "$tmp"
    printf '    wrote %s\n' "$path"
  fi
  return 0
}

while (($#)); do
  case $1 in
    --user) DEPLOY_USER=${2:?--user needs a value}; shift 2 ;;
    --pubkey-file) PUBKEY_FILE=${2:?--pubkey-file needs a value}; shift 2 ;;
    --ssh-port) SSH_PORT=${2:?--ssh-port needs a value}; shift 2 ;;
    --no-docker) INSTALL_DOCKER=0; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h | --help) usage 0 ;;
    *) printf 'unknown option: %s\n\n' "$1" >&2; usage 2 ;;
  esac
done

[[ $DEPLOY_USER =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "invalid user name: $DEPLOY_USER"
if [[ ! $SSH_PORT =~ ^[0-9]+$ ]] || ((SSH_PORT < 1 || SSH_PORT > 65535)); then
  die "invalid SSH port: $SSH_PORT"
fi
((EUID == 0)) || ((DRY_RUN)) || die "run as root (sudo), or use --dry-run"

if [[ -r /etc/os-release ]]; then
  # shellcheck disable=SC1091
  . /etc/os-release
  [[ ${ID:-} == ubuntu ]] || log "warning: written for Ubuntu 24.04, detected ${PRETTY_NAME:-unknown}"
fi

pubkey=""
if [[ -n $PUBKEY_FILE ]]; then
  [[ -r $PUBKEY_FILE ]] || die "cannot read $PUBKEY_FILE"
  pubkey=$(head -n1 "$PUBKEY_FILE")
  [[ $pubkey =~ ^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh.com)\  ]] ||
    die "$PUBKEY_FILE does not look like an SSH public key"
fi

((DRY_RUN)) && log "DRY RUN: nothing will be changed"
export DEBIAN_FRONTEND=noninteractive

# ------------------------------------------------------------------ packages
log "packages"
wanted=(ufw fail2ban unattended-upgrades ca-certificates curl gnupg)
missing=()
for pkg in "${wanted[@]}"; do
  status=$(dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null || true)
  [[ $status == "install ok installed" ]] || missing+=("$pkg")
done
run apt-get update -q
run apt-get -y -q upgrade
if ((${#missing[@]})); then
  run apt-get install -y -q --no-install-recommends "${missing[@]}"
else
  skip "all base packages installed"
fi

# --------------------------------------------------------------- deploy user
log "deploy user: $DEPLOY_USER"
if id "$DEPLOY_USER" >/dev/null 2>&1; then
  skip "user exists"
else
  run adduser --disabled-password --gecos "" "$DEPLOY_USER"
fi
if in_group "$DEPLOY_USER" sudo; then
  skip "in sudo group"
else
  run usermod -aG sudo "$DEPLOY_USER"
fi

home_dir=$(getent passwd "$DEPLOY_USER" 2>/dev/null | cut -d: -f6 || true)
home_dir=${home_dir:-/home/$DEPLOY_USER}
auth_keys="$home_dir/.ssh/authorized_keys"
if [[ -n $pubkey ]]; then
  if [[ -f $auth_keys ]] && grep -qxF "$pubkey" "$auth_keys"; then
    skip "key already authorized"
  else
    run install -d -m 700 -o "$DEPLOY_USER" -g "$DEPLOY_USER" "$home_dir/.ssh"
    if ((DRY_RUN)); then
      printf '    would append key to %s\n' "$auth_keys"
    else
      printf '%s\n' "$pubkey" >>"$auth_keys"
      chown "$DEPLOY_USER:$DEPLOY_USER" "$auth_keys"
      chmod 600 "$auth_keys"
    fi
  fi
elif [[ ! -s $auth_keys ]] && ((!DRY_RUN)); then
  die "$auth_keys is empty and no --pubkey-file given; refusing to disable password login"
fi

# The deploy user runs `sudo` for maintenance with its own password. Set one
# now if it has none, otherwise sudo is unusable after SSH hardening.
if ((!DRY_RUN)) && [[ $(passwd -S "$DEPLOY_USER" | awk '{print $2}') != P ]]; then
  if [[ -t 0 ]]; then
    log "set a sudo password for $DEPLOY_USER"
    passwd "$DEPLOY_USER"
  else
    log "warning: $DEPLOY_USER has no password; run 'passwd $DEPLOY_USER' as root so sudo works"
  fi
fi

# ------------------------------------------------------------------ firewall
log "firewall (ufw)"
ufw_rules=$(ufw show added 2>/dev/null || true)
for rule in "default deny incoming" "default allow outgoing"; do
  # Defaults are cheap and idempotent to re-apply.
  read -r -a rule_args <<<"$rule"
  run ufw "${rule_args[@]}"
done
for port in "${SSH_PORT}/tcp" 80/tcp 443/tcp; do
  if grep -qE "ufw (limit|allow) ${port}\$" <<<"$ufw_rules"; then
    skip "rule for $port exists"
  elif [[ $port == "${SSH_PORT}/tcp" ]]; then
    # "limit" = allow, but block an IP opening 6+ connections in 30s.
    run ufw limit "$port"
  else
    run ufw allow "$port"
  fi
done
if [[ $(ufw status 2>/dev/null || true) == *"Status: active"* ]]; then
  skip "ufw active"
else
  run ufw --force enable
fi
# Note: ports published by Docker bypass ufw (Docker writes its own iptables
# rules). compose.yaml only publishes 80/443 publicly and binds Grafana to
# 127.0.0.1, so this is consistent; don't publish DB ports.

# ------------------------------------------------------------------ fail2ban
log "fail2ban"
if write_file /etc/fail2ban/jail.d/sshd.local 0644 <<EOF; then
[sshd]
enabled  = true
port     = ${SSH_PORT}
backend  = systemd
maxretry = 5
findtime = 10m
bantime  = 1h
EOF
  run systemctl restart fail2ban
fi
run systemctl enable --now fail2ban

# ------------------------------------------------------- unattended upgrades
log "unattended-upgrades"
write_file /etc/apt/apt.conf.d/20auto-upgrades 0644 <<'EOF' || true
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
EOF
write_file /etc/apt/apt.conf.d/52selfhost-unattended 0644 <<'EOF' || true
// Security updates only (the Ubuntu default origins); reboot at 04:30 if a
// kernel or libc update needs it. Containers come back via restart policies.
Unattended-Upgrade::Remove-Unused-Dependencies "true";
Unattended-Upgrade::Automatic-Reboot "true";
Unattended-Upgrade::Automatic-Reboot-Time "04:30";
EOF

# ---------------------------------------------------------------- SSH config
log "SSH hardening"
# Ubuntu 24.04 includes /etc/ssh/sshd_config.d/*.conf first, and sshd uses the
# first value it reads, so a low-numbered drop-in wins over the defaults.
if write_file /etc/ssh/sshd_config.d/10-hardening.conf 0644 <<EOF; then
Port ${SSH_PORT}
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
AuthenticationMethods publickey
PermitEmptyPasswords no
X11Forwarding no
MaxAuthTries 3
LoginGraceTime 30
ClientAliveInterval 300
ClientAliveCountMax 2
AllowUsers ${DEPLOY_USER}
EOF
  if ((DRY_RUN)); then
    printf '    would validate with sshd -t and reload ssh\n'
  else
    sshd -t || die "sshd config invalid; fix /etc/ssh/sshd_config.d/10-hardening.conf before logging out"
    # 24.04 uses socket activation; a port change needs the socket restarted.
    if systemctl is-active --quiet ssh.socket; then
      systemctl daemon-reload
      systemctl restart ssh.socket
    fi
    systemctl reload ssh || systemctl restart ssh
  fi
fi

# -------------------------------------------------------------------- docker
if ((INSTALL_DOCKER)); then
  log "Docker Engine"
  if command -v docker >/dev/null && docker compose version >/dev/null 2>&1; then
    skip "docker + compose plugin installed"
  else
    run install -m 0755 -d /etc/apt/keyrings
    run curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
    run chmod a+r /etc/apt/keyrings/docker.asc
    codename=${VERSION_CODENAME:-noble}
    arch=$(dpkg --print-architecture 2>/dev/null || echo amd64)
    write_file /etc/apt/sources.list.d/docker.list 0644 <<EOF || true
deb [arch=${arch} signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu ${codename} stable
EOF
    run apt-get update -q
    run apt-get install -y -q docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  fi
  if in_group "$DEPLOY_USER" docker; then
    skip "$DEPLOY_USER in docker group"
  else
    # Membership of "docker" is root-equivalent; it is the deploy user's job.
    run usermod -aG docker "$DEPLOY_USER"
  fi
  run install -d -m 0750 -o "$DEPLOY_USER" -g "$DEPLOY_USER" /opt/selfhost /var/backups/selfhost
fi

log "done"
cat <<EOF

Next steps:
  1. In a NEW terminal, confirm:  ssh -p ${SSH_PORT} ${DEPLOY_USER}@<server>
  2. Only then close this root session.
  3. Continue with "Deploy" in README.md.
EOF
