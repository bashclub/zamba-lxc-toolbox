#!/bin/bash

# Roster RMM server (https://github.com/boonkerz/roster) - single Go binary with
# embedded SQLite, no reverse proxy or database required.

set -euo pipefail

source /root/functions.sh
source /root/zamba.conf
source /root/constants-service.conf

DEBIAN_FRONTEND=noninteractive DEBIAN_PRIORITY=critical apt install --no-install-recommends -y -qq ca-certificates curl ssl-cert jq

useradd --system --no-create-home --shell /usr/sbin/nologin roster || true

DATA_DIR="/${LXC_SHAREFS_MOUNTPOINT}"
mkdir -p "$DATA_DIR"
chown -R roster:roster "$DATA_DIR"
chmod 750 "$DATA_DIR"

mkdir -p /opt/roster /etc/roster

# roster-update: downloads the latest roster-server-linux-amd64 release asset and
# verifies it against the release's own SHA256SUMS before installing it. Lives
# outside of /opt/roster so the service account never needs write access to it.
cat << 'EOF' > /usr/local/sbin/roster-update
#!/bin/bash
set -euo pipefail
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

REPO=boonkerz/roster
BIN=/opt/roster/roster-server
STATE=/var/lib/roster-update
SERVICE=roster.service
ASSET=roster-server-linux-amd64

log() { echo "roster-update: $*"; logger -t roster-update -- "$*" 2>/dev/null || true; }
die() { log "ERROR: $*"; exit 1; }

force=0
[ "${1:-}" = "--force" ] && force=1

mkdir -p "$STATE"
chmod 700 "$STATE"
exec 9> "$STATE/lock"
flock -n 9 || { log "already running"; exit 0; }

release_json=$(curl -fsS --max-time 30 "https://api.github.com/repos/${REPO}/releases/latest") || die "could not reach GitHub API"
tag=$(echo "$release_json" | jq -r .tag_name)
[ -n "$tag" ] && [ "$tag" != "null" ] || die "no tag_name in release response"

if [ "$force" -eq 0 ] && [ -x "$BIN" ] && [ "$(cat "$STATE/tag" 2>/dev/null)" = "$tag" ]; then
  exit 0
fi
if [ "$force" -eq 0 ] && [ "$(cat "$STATE/failed" 2>/dev/null)" = "$tag" ]; then
  log "skipping $tag, it failed before (use --force to retry)"
  exit 0
fi
log "new release $tag"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

bin_url=$(echo "$release_json" | jq -r --arg a "$ASSET" '.assets[] | select(.name == $a) | .browser_download_url')
sums_url=$(echo "$release_json" | jq -r '.assets[] | select(.name == "SHA256SUMS") | .browser_download_url')
[ -n "$bin_url" ] && [ "$bin_url" != "null" ] || die "release $tag has no asset $ASSET"
[ -n "$sums_url" ] && [ "$sums_url" != "null" ] || die "release $tag has no SHA256SUMS"

curl -fsSL --max-time 300 -o "$work/$ASSET" "$bin_url" || die "download of $ASSET failed"
curl -fsSL --max-time 60 -o "$work/SHA256SUMS" "$sums_url" || die "download of SHA256SUMS failed"

( cd "$work" && grep -E " ${ASSET}\$" SHA256SUMS | sha256sum -c --quiet - ) || die "checksum mismatch for $ASSET"

new_version=$(chmod +x "$work/$ASSET" && "$work/$ASSET" version 2>/dev/null | head -n1) || die "new binary does not run"
old_version=$("$BIN" version 2>/dev/null | head -n1 || true)
old_version=${old_version:-none}

have_unit=0
systemctl cat "$SERVICE" > /dev/null 2>&1 && have_unit=1
was_active=0
[ "$have_unit" -eq 1 ] && systemctl is-active --quiet "$SERVICE" && was_active=1
[ "$was_active" -eq 1 ] && systemctl stop "$SERVICE"

install -o root -g root -m 0755 "$work/$ASSET" "$BIN.new"
rm -f "$BIN.old"
[ -e "$BIN" ] && mv "$BIN" "$BIN.old"
mv "$BIN.new" "$BIN"

if [ "$was_active" -eq 1 ]; then
  systemctl start "$SERVICE" || true
  ok=0
  for _ in $(seq 1 30); do
    systemctl is-active --quiet "$SERVICE" && { ok=1; break; }
    sleep 1
  done
  if [ "$ok" -ne 1 ]; then
    log "ERROR: $new_version did not start, rolling back to $old_version"
    systemctl stop "$SERVICE" || true
    [ -e "$BIN.old" ] && { rm -f "$BIN"; mv "$BIN.old" "$BIN"; }
    systemctl start "$SERVICE" || true
    echo "$tag" > "$STATE/failed"
    exit 1
  fi
fi

echo "$tag" > "$STATE/tag"
rm -f "$STATE/failed"
log "updated from $old_version to $new_version ($tag)"
EOF
chmod 0755 /usr/local/sbin/roster-update

/usr/local/sbin/roster-update --force

# Check for a new Roster release after every apt run. Only installed when the
# release tag changed; a failed check never fails apt.
cat << 'EOF' > /etc/apt/apt.conf.d/80-roster-apt-hook
DPkg::Post-Invoke {"/usr/local/sbin/roster-update || true";};
EOF

cat << EOF > /etc/roster/roster.env
ROSTER_ADDR=${ROSTER_ADDR}
ROSTER_DB=sqlite://${DATA_DIR}/inventory.db
ROSTER_SECRET_KEY_FILE=${DATA_DIR}/secret.key
ROSTER_SEED_ADMIN_USER=${ROSTER_SEED_ADMIN_USER}
ROSTER_SEED_ADMIN_PASSWORD=${ROSTER_SEED_ADMIN_PASSWORD}
ROSTER_REQUIRE_2FA=true
ROSTER_UPDATE_CHECK=true
ROSTER_BEHIND_PROXY=${ROSTER_BEHIND_PROXY}
ROSTER_SECURE_COOKIE=${ROSTER_SECURE_COOKIE}
ROSTER_EXTERNAL_URL=${ROSTER_EXTERNAL_URL}
EOF
chown root:roster /etc/roster/roster.env
chmod 640 /etc/roster/roster.env

cat << EOF > /etc/systemd/system/roster.service
[Unit]
Description=Roster RMM Server
Documentation=https://github.com/boonkerz/roster
After=network.target

[Service]
User=roster
Group=roster
EnvironmentFile=/etc/roster/roster.env
ExecStart=/opt/roster/roster-server run
WorkingDirectory=${DATA_DIR}
Restart=always
RestartSec=5
LimitNOFILE=1048576
PrivateTmp=true
PrivateDevices=true
ProtectHome=true
ProtectSystem=strict
ReadWriteDirectories=${DATA_DIR}
AmbientCapabilities=CAP_NET_BIND_SERVICE

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable --now roster

echo -e "Your Roster RMM installation is now complete. Please continue with setup in your Browser:\nURL:\t\thttp://$(echo ${LXC_IP} | cut -d'/' -f1)${ROSTER_ADDR}\t(plain HTTP - set ROSTER_TLS_CERT/ROSTER_TLS_KEY in /etc/roster/roster.env to serve TLS directly, or put a reverse proxy in front)\nLogin:\t\t${ROSTER_SEED_ADMIN_USER}\nPassword:\t${ROSTER_SEED_ADMIN_PASSWORD}\n\nChange the password on first login. For operation behind a reverse proxy, see docs/configuration.md (ROSTER_BEHIND_PROXY, ROSTER_SECURE_COOKIE, ROSTER_EXTERNAL_URL in /etc/roster/roster.env) and forward WebSocket upgrades with timeouts >= 60s.\n\n"
