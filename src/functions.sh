#!/bin/bash
#
# This script has basic functions like a random password generator
LXC_RANDOMPWD=32

random_password() {
    set +o pipefail
    LC_CTYPE=C tr -dc 'a-zA-Z0-9' < /dev/urandom 2>/dev/null | head -c${LXC_RANDOMPWD}
}

generate_dhparam() {
    openssl dhparam -dsaparam -out /etc/nginx/dhparam.pem 2048
    cat << EOF > /etc/cron.monthly/generate-dhparams
#!/bin/bash
openssl dhparam -out /etc/nginx/dhparam.gen 4096 > /dev/null 2>&1
mv /etc/nginx/dhparam.gen /etc/nginx/dhparam.pem
systemctl restart nginx
EOF
    chmod +x /etc/cron.monthly/generate-dhparams
}

apt_repo() {
    apt_name=$1
    apt_key_url=$2
    apt_key_path=/usr/share/keyrings/${apt_name}-archive-keyring.gpg
    apt_repo_url=$3
    apt_suites=$4
    apt_components=$5
    tmp_key_file=$(mktemp)
    if ! curl -fsSL -o "${tmp_key_file}" "${apt_key_url}"; then
        echo "❌ Fehler beim Herunterladen des Schlüssels."
        rm -f "${tmp_key_file}"
        exit 1
    fi
    # Detect an ASCII-armored key by its content: `file` is not always installed
    # and does not call every armored key "ASCII" (#141)
    if grep -q -- "-----BEGIN PGP PUBLIC KEY BLOCK-----" "${tmp_key_file}"; then
        echo "🔍 Format erkannt: ASCII. Konvertiere den Schlüssel..."
        # Wenn es ASCII ist, konvertiere es mit --dearmor
        if gpg --batch --yes --dearmor -o "${apt_key_path}" "${tmp_key_file}"; then
            rm -f "${tmp_key_file}"
            chmod 644 ${apt_key_path}
            echo "✅ Schlüssel erfolgreich nach ${apt_key_path} konvertiert."
        else
            echo "❌ Fehler bei der Konvertierung des ASCII-Schlüssels."
            rm -f "${tmp_key_file}" # Temporäre Datei aufräumen
            exit 1
        fi
    else
        echo "🔍 Format erkannt: Binär. Kopiere den Schlüssel direkt..."
        # Wenn es kein ASCII ist, gehen wir von Binär aus und verschieben die Datei
        if mv "${tmp_key_file}" "${apt_key_path}"; then
            echo "✅ Schlüssel erfolgreich nach ${apt_key_path} kopiert."
            chmod 644 ${apt_key_path}
        else
            echo "❌ Fehler beim Kopieren des binären Schlüssels."
            rm -f "${tmp_key_file}"
            exit 1
        fi
    fi

    if [[ $(lsb_release -r | cut -f2) -gt 12 ]]; then
        cat << EOF > /etc/apt/sources.list.d/${apt_name}.sources
Types: deb
URIs: $apt_repo_url
Suites: $apt_suites
Components: $apt_components
Enabled: yes
Signed-By: $apt_key_path
EOF
    else
        echo "deb [signed-by=${apt_key_path}] ${apt_repo_url} ${apt_suites} ${apt_components}" > /etc/apt/sources.list.d/${apt_name}.list
    fi
}

#### Set repo and install Nginx ####
inst_nginx() {
    apt_repo "nginx" "https://nginx.org/keys/nginx_signing.key" "http://nginx.org/packages/mainline/debian" "$(lsb_release -cs)" "nginx"
    apt update && DEBIAN_FRONTEND=noninteractive DEBIAN_PRIORITY=critical apt install -y -qq --no-install-recommends nginx
}

#### Set repo and install PHP ####
inst_php() {
    PHP_MODULES=${1}
    PHP_VERSION=${2:-8.4}
    IFS=',' read -ra MODULE_ARRAY <<< "$PHP_MODULES"
    PKGS=()
    for PHP_MODULE in "${MODULE_ARRAY[@]}"; do
        PKGS+=( "php${PHP_VERSION}-${PHP_MODULE}" )
    done
    apt_repo "php" "https://packages.sury.org/php/apt.gpg" "https://packages.sury.org/php/" "$(lsb_release -sc)" "main"
    apt update && DEBIAN_FRONTEND=noninteractive DEBIAN_PRIORITY=critical apt install -y -qq --no-install-recommends php-common "${PKGS[@]}"
}

#### Set repo and install Postgresql ####
# First paramater is postgres version, default ist curren version postgres 18
inst_postgresql() {
    POSTGRES_VERSION=${1:-18}
    
    apt_repo "postgresql" "https://www.postgresql.org/media/keys/ACCC4CF8.asc" "http://apt.postgresql.org/pub/repos/apt" "$(lsb_release -cs)-pgdg" "main"
    apt update && DEBIAN_FRONTEND=noninteractive DEBIAN_PRIORITY=critical apt install -y -qq --no-install-recommends postgresql-${POSTGRES_VERSION}
}

#### Set repo and install Crowdsec ####
inst_crowdsec() {
    apt_repo "crowdsec" "https://packagecloud.io/crowdsec/crowdsec/gpgkey" "https://packagecloud.io/crowdsec/crowdsec/any" "any" "main"
    apt update && DEBIAN_FRONTEND=noninteractive DEBIAN_PRIORITY=critical apt install -y -qq --no-install-recommends crowdsec
    DEBIAN_FRONTEND=noninteractive DEBIAN_PRIORITY=critical apt install -y -qq --no-install-recommends crowdsec-firewall-bouncer-nftables
}

#### crowdsec in the nextcloud container ####
# Logs of nextcloud (LOGFILE) and nginx in /etc/crowdsec/acquis.d; the reverse
# proxies (PROXY: address or CIDR) are whitelisted, so crowdsec never bans
# them. Older installers appended the nextcloud log to acquis.yaml with a
# wrong path (/var/log/nextcloud), that block is removed.
# usage: nextcloud_crowdsec LOGFILE [PROXY...]
nextcloud_crowdsec() {
    local log=$1 p wl=/etc/crowdsec/parsers/s02-enrich/zamba-proxies.yaml ips=() cidrs=()
    shift
    install -d -m 0755 /etc/crowdsec/acquis.d /etc/crowdsec/parsers/s02-enrich
    if grep -qs '^ - /var/log/nextcloud/nextcloud.log$' /etc/crowdsec/acquis.yaml; then
        perl -0pi -e 's/filenames:\n - \/var\/log\/nextcloud\/nextcloud\.log\nlabels:\n  type: Nextcloud\n---\n//' /etc/crowdsec/acquis.yaml
    fi
    printf 'filenames:\n  - %s\nlabels:\n  type: Nextcloud\n' "$log" > /etc/crowdsec/acquis.d/nextcloud.yaml
    if ! grep -qs '/var/log/nginx' /etc/crowdsec/acquis.yaml /etc/crowdsec/acquis.d/*.yaml; then
        printf 'filenames:\n  - /var/log/nginx/*.log\nlabels:\n  type: nginx\n' > /etc/crowdsec/acquis.d/nginx.yaml
    fi
    for p in "$@"; do
        if [[ $p == */* ]]; then cidrs+=("$p"); else ips+=("$p"); fi
    done
    if [ $(( ${#ips[@]} + ${#cidrs[@]} )) -eq 0 ]; then
        rm -f "$wl"
        return 0
    fi
    {
        printf 'name: zamba/proxies\ndescription: "reverse proxies in front of nextcloud, never banned"\n'
        printf 'whitelist:\n  reason: "reverse proxy (NEXTCLOUD_REVPROX)"\n'
        if [ ${#ips[@]} -gt 0 ]; then
            printf '  ip:\n'
            printf '    - "%s"\n' "${ips[@]}"
        fi
        if [ ${#cidrs[@]} -gt 0 ]; then
            printf '  cidr:\n'
            printf '    - "%s"\n' "${cidrs[@]}"
        fi
    } > "$wl"
}

#### Set repo and install Docker ####
inst_docker() {
    apt_repo "docker" "https://download.docker.com/linux/debian/gpg" "https://download.docker.com/linux/debian" "$(lsb_release -cs)" stable
    apt update
    DEBIAN_FRONTEND=noninteractive DEBIAN_PRIORITY=critical apt install -y -qq docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin pwgen
}
#### Set repo and install MongoDB ####
inst_mongodb() {
    MONGODB_VERSION=${1:-8.0}

    apt_repo "mongodb" "https://www.mongodb.org/static/pgp/server-$MONGODB_VERSION.asc" "http://repo.mongodb.org/apt/debian" "bookworm/mongodb-org/$MONGODB_VERSION" "main"
    apt update
    DEBIAN_FRONTEND=noninteractive DEBIAN_PRIORITY=critical apt install -y -qq mongodb-org
}

#### Set repo and install MongoDB ####
inst_bashclub() {
    BASHCLUB_COMPONENT=${1:-release}

    apt_repo "bashclub-$BASHCLUB_COMPONENT" "https://apt.bashclub.org/gpg/bashclub.pub" "https://apt.bashclub.org/$BASHCLUB_COMPONENT" "$(lsb_release -cs)" "main"
    apt update
}

#### Online and offline backup of a samba AD DC ####
# Writes /usr/local/bin/smb-backup with a daily cron job. The online backup
# authenticates with the administrator keytab /root/admin.keytab (created by
# zmb-root-map), so no password is stored on disk (#133).
inst_smb_backup() {
    cat << EOF > /etc/default/smb-backup
# Settings of /usr/local/bin/smb-backup
BACKUP_DIR=/${LXC_SHAREFS_MOUNTPOINT}
SERVER=${LXC_HOSTNAME}.${LXC_DOMAIN}
KEYTAB=/root/admin.keytab
# Offline backup (samba bug 15668: with samba running it can hang for good,
# while samba writes to sam.ldb):
#   stop  stop samba-ad-dc for the offline backup, start it again (default)
#   live  back up while samba runs, stopped after OFFLINE_TIMEOUT
#   off   online backup only
OFFLINE=stop
OFFLINE_TIMEOUT=30m
EOF

    cat << 'EOF' > /usr/local/bin/smb-backup
#!/bin/bash
# Online and offline backup of this samba AD DC.
# usage: smb-backup [KEEP]   keeps the newest KEEP backups of each kind (default: 7)
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
set -u
. /etc/default/smb-backup

keep=${1:-7}
if ! [[ "$keep" =~ ^[1-9][0-9]*$ ]]; then
  echo "usage: $0 [KEEP]   KEEP: number of backups to keep, at least 1" >&2
  exit 2
fi

# settings files of older installations have no OFFLINE
OFFLINE=${OFFLINE:-stop}
OFFLINE_TIMEOUT=${OFFLINE_TIMEOUT:-30m}
case $OFFLINE in
  stop|live|off) ;;
  *) echo "OFFLINE=$OFFLINE in /etc/default/smb-backup: stop, live or off" >&2; exit 2 ;;
esac

# a hanging run must not pile up behind it
exec 9> /run/smb-backup.lock
if ! flock -n 9; then
  echo "$(date) smb-backup runs already, nothing done"
  exit 1
fi

rc=0
mkdir -p "$BACKUP_DIR/online" "$BACKUP_DIR/offline"

prune () {
  # the file names end with a timestamp, so sorting by name sorts by age
  find "$BACKUP_DIR/$1" -maxdepth 1 -type f -name '*.tar.bz2' | sort | head -n "-$keep" | xargs -r -d '\n' rm -f --
}

echo "$(date) Starting samba-ad-dc online backup"
ccache=$(mktemp)
principal=$(klist -k "$KEYTAB" 2>/dev/null | awk 'NR > 3 { print $2; exit }')
if [ -n "$principal" ] \
   && KRB5CCNAME="FILE:$ccache" kinit -k -t "$KEYTAB" "$principal" \
   && samba-tool domain backup online --targetdir="$BACKUP_DIR/online" --server="$SERVER" \
        --use-kerberos=required --use-krb5-ccache="FILE:$ccache" < /dev/null ; then
  # --use-krb5-ccache, not KRB5CCNAME: with KRB5CCNAME alone the SMB part
  # (sysvol) asks for the password on a terminal, e.g. in install.sh
  echo "$(date) Finished samba-ad-dc online backup. Cleaning up old online backups..."
  prune online
else
  echo "$(date) samba-ad-dc online backup failed"
  rc=$((rc + 1))
fi
KRB5CCNAME="FILE:$ccache" kdestroy -q 2> /dev/null
rm -f "$ccache"

[ "$OFFLINE" = off ] && exit $rc

stopped=0
start_samba () {
  [ $stopped -eq 1 ] || return 0
  stopped=0
  # 9>&-: samba must not keep the lock of this run
  systemctl start samba-ad-dc 9>&- && echo "$(date) samba-ad-dc started again" \
    || { echo "$(date) ERROR: samba-ad-dc does not start again"; rc=$((rc + 1)); }
}
trap 'start_samba' EXIT
trap 'exit 1' INT TERM HUP
if [ "$OFFLINE" = stop ] && systemctl -q is-active samba-ad-dc; then
  echo "$(date) Stopping samba-ad-dc for the offline backup"
  stopped=1
  systemctl stop samba-ad-dc
fi

echo "$(date) Starting samba-ad-dc offline backup"
timeout -k 60 "$OFFLINE_TIMEOUT" samba-tool domain backup offline --targetdir="$BACKUP_DIR/offline" < /dev/null
orc=$?
if [ $orc -eq 0 ]; then
  echo "$(date) Finished samba-ad-dc offline backup. Cleaning up old offline backups..."
  prune offline
elif [ $orc -eq 124 ] || [ $orc -eq 137 ]; then
  # the copy hangs in a lock of sam.ldb (samba bug 15668): end it, so samba
  # gets the lock back
  pkill -KILL -x mdb_copy 2> /dev/null
  echo "$(date) samba-ad-dc offline backup stopped after $OFFLINE_TIMEOUT (samba bug 15668, see OFFLINE in /etc/default/smb-backup)"
  rc=$((rc + 1))
else
  echo "$(date) samba-ad-dc offline backup failed"
  rc=$((rc + 1))
fi
start_samba

exit $rc
EOF
    chmod 0750 /usr/local/bin/smb-backup

    cat << EOF > /etc/cron.d/smb-backup
0 23 * * * root /usr/local/bin/smb-backup 7 >> /var/log/smb-backup.log 2>&1
EOF

    cat << EOF > /etc/logrotate.d/smb-backup
/var/log/smb-backup.log {
        weekly
        rotate 12
        compress
        delaycompress
        missingok
        notifempty
        create 644 root root
}
EOF
}

#### Samba domain member (zmb-member, zmb-cups) ####
# Writes /etc/krb5.conf and the [global] section all domain members share to
# /etc/samba/smb.conf. The caller appends its own [global] lines and shares.
# ID mapping (ZMB_IDMAP_BACKEND):
#   rid (default): IDs computed from the SID, the same on every member;
#                  works with every DC (Windows, UCS, samba)
#   ad:            uidNumber/gidNumber from AD (RFC2307); users and groups
#                  without them are not visible. For UCS and domains that
#                  keep these attributes.
zmb_member_conf() {
    local backend=${ZMB_IDMAP_BACKEND:-rid} range
    case $backend in
        rid) range=${ZMB_IDMAP_RANGE:-10000-999999} ;;
        ad) range=${ZMB_IDMAP_RANGE:-2000-999999} ;;
        *) echo "ZMB_IDMAP_BACKEND must be rid or ad, not $backend" >&2; exit 1 ;;
    esac

    [ -f /etc/krb5.conf ] && mv /etc/krb5.conf /etc/krb5.conf.bak
    cat > /etc/krb5.conf << EOF
[libdefaults]
	default_realm = $ZMB_REALM
	dns_lookup_realm = false
	dns_lookup_kdc = true
EOF

    [ -f /etc/samba/smb.conf ] && mv /etc/samba/smb.conf /etc/samba/smb.conf.bak
    cat > /etc/samba/smb.conf << EOF
[global]
	workgroup = $ZMB_DOMAIN
	security = ADS
	realm = $ZMB_REALM
	server string = %h server

	vfs objects = acl_xattr shadow_copy2
	map acl inherit = Yes
	store dos attributes = Yes

	idmap config * : backend = tdb
	idmap config * : range = 3000000-3999999
	idmap config $ZMB_DOMAIN : backend = $backend
	idmap config $ZMB_DOMAIN : range = $range
EOF
    if [ "$backend" = ad ]; then
        cat >> /etc/samba/smb.conf << EOF
	idmap config $ZMB_DOMAIN : schema_mode = rfc2307
	idmap config $ZMB_DOMAIN : unix_nss_info = yes
EOF
    fi
    cat >> /etc/samba/smb.conf << 'EOF'

	winbind refresh tickets = Yes
	winbind use default domain = Yes
	winbind separator = /
	winbind nested groups = yes

	template homedir = /home/%U
	template shell = /bin/bash
	bind interfaces only = Yes
	interfaces = lo eth0
	log file = /var/log/samba/log.%m
	logging = syslog
	max log size = 1000
	panic action = /usr/share/samba/panic-action %d

	dns proxy = No
	shadow: snapdir = .zfs/snapshot
	shadow: sort = desc
	shadow: format = -%Y-%m-%d-%H%M
	shadow: snapprefix = ^zfs-auto-snap_\(frequent\)\{0,1\}\(hourly\)\{0,1\}\(daily\)\{0,1\}\(weekly\)\{0,1\}\(monthly\)\{0,1\}\(backup\)\{0,1\}\(manual\)\{0,1\}
	shadow: delimiter = -20
EOF
}

# Joins the domain with a Kerberos ticket of ZMB_ADMIN_USER (no password on
# the command line), sets up NSS and PAM for the domain users.
zmb_member_join() {
    printf '%s\n' "$ZMB_ADMIN_PASS" | kinit "$ZMB_ADMIN_USER@$ZMB_REALM"
    net ads join --use-kerberos=required createcomputer=Computers
    kdestroy -q || true

    sed -i -E '/^(passwd|group):/ { /winbind/! s/$/ winbind/ }' /etc/nsswitch.conf
    sed -i "s|#WINBINDD_OPTS=|WINBINDD_OPTS=|" /etc/default/winbind
    grep -q pam_mkhomedir /etc/pam.d/common-session \
        || echo "session optional        pam_mkhomedir.so skel=/etc/skel umask=077" >> /etc/pam.d/common-session
    systemctl restart winbind
    # winbind needs a moment for the first connection to the DC
    for _ in $(seq 1 30); do
        wbinfo -t > /dev/null 2>&1 && return 0
        sleep 2
    done
    echo "winbind cannot reach the domain (wbinfo -t)" >&2
    return 1
}

# SeDiskOperatorPrivilege on this member for the group Domain Admins (found by
# its SID, so the name in any language works): the domain admins may change
# the share permissions remotely (SAMFSCON, Computer Management of Windows).
zmb_member_grant_disk_operator() {
    local dom_sid name
    dom_sid=$(wbinfo -D "$ZMB_DOMAIN" | awk '$1 == "SID" {print $3}')
    [ -n "$dom_sid" ] || { echo "cannot find the SID of the domain $ZMB_DOMAIN" >&2; return 1; }
    # "DOMAIN/Domain Admins 2": separator of winbind, type at the end
    name=$(wbinfo -s "$dom_sid-512" | sed -E 's/ [0-9]+$//; s|/|\\|')
    net sam rights grant "$name" SeDiskOperatorPrivilege
}

# Services around samba on a DC (zmb-ad, zmb-ad-join), before its first start
zmb_dc_services() {
    # chrony runs as _chrony and needs the socket of samba to sign the time
    # for domain members (MS-SNTP); samba itself creates the directory for
    # root only, but accepts another group
    install -d -o root -g _chrony -m 0750 /var/lib/samba/ntp_signd

    # samba ends with 127 when it is stopped: not a failure
    install -d -m 0755 /etc/systemd/system/samba-ad-dc.service.d
    printf '[Service]\nSuccessExitStatus=127\n' > /etc/systemd/system/samba-ad-dc.service.d/exit-status.conf

    # the unit of debian is bound to smbd.service, which never runs on a DC
    if [ -f /usr/lib/systemd/system/wsdd2.service ]; then
        sed 's/smbd\.service/samba-ad-dc.service/g' /usr/lib/systemd/system/wsdd2.service > /etc/systemd/system/wsdd2.service
    fi
    systemctl daemon-reload
}

# Root mapping and hardening of a zamba samba container, see the scripts
# zmb-root-map and zmb-harden (pushed by install.sh to /usr/local/sbin).
zmb_finish() {
    /usr/local/sbin/zmb-root-map
    if [ "${ZMB_HARDENING:-base}" != off ]; then
        /usr/local/sbin/zmb-harden --level "${ZMB_HARDENING:-base}" --yes
    fi
}

#### SAMADCON and SAMFSCON (Dennis Bäumer) as podman quadlets ####
# Both consoles have the same shape: nginx on 8443 (https) and 8080 (redirect
# to https), running as uid 1000, named volumes, Kerberos caches in /dev/shm.
# Updated by podman-auto-update.timer.
# usage: sam_console_quadlet NAME PUBLISH HTTPS_PORT HTTP_PORT PUBLIC_HOST [EXTRA]
#   NAME         samadcon or samfscon (image ghcr.io/onlinecrash24/NAME)
#   PUBLISH      address to publish on, empty: every interface
#   EXTRA        further lines for the [Container] section
# The console creates a self-signed certificate in the volume NAME-tls
# (podman volume inspect NAME-tls); a real one goes there as server.crt and
# server.key. Named volumes, because the console runs as uid 1000, which can
# be a local account of the container.
sam_console_quadlet() {
    local name=$1 publish=${2:+$2:} https=$3 http=$4 public=$5 extra=${6:-} var=${1^^}
    DEBIAN_FRONTEND=noninteractive DEBIAN_PRIORITY=critical apt install -y -o DPkg::options::="--force-confdef" -o DPkg::options::="--force-confold" podman
    install -d -m 0755 /etc/containers/systemd
    cat << EOF > "/etc/containers/systemd/$name.container"
# $var, written by the zamba-lxc-toolbox (sam_console_quadlet)
[Unit]
Description=$var, https://$public:$https
Wants=network-online.target
After=network-online.target smbd.service samba-ad-dc.service

[Container]
Image=ghcr.io/onlinecrash24/$name:latest
ContainerName=$name
AutoUpdate=registry
Environment=${var}_PUBLIC_HOST=$public
Environment=${var}_PUBLIC_HTTPS_PORT=$https
Environment=${var}_LOG_LEVEL=INFO
$extra
PublishPort=$publish$https:8443
PublishPort=$publish$http:8080
Volume=$name-tls:/etc/$name/tls
Volume=$name-cache:/var/cache/$name
Volume=$name-data:/var/lib/$name
Volume=$name-logs:/var/log/$name
ShmSize=64m
Tmpfs=/run/$name:mode=0700,size=8m,U
NoNewPrivileges=true
DropCapability=ALL

[Service]
Restart=always
TimeoutStartSec=900

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl restart "$name.service"
    systemctl enable --now podman-auto-update.timer
}

# address of this container: LXC_IP, or with dhcp the one it has now
lxc_ipv4() {
    local ip=${LXC_IP:-dhcp}
    ip=${ip%/*}
    [[ $ip =~ ^[0-9.]+$ ]] || ip=$(ip -4 -o addr show scope global | awk '{sub(/\/.*/, "", $4); print $4; exit}')
    echo "$ip"
}

#### SAMFSCON, the Samba FileServer Console, on the samba server itself ####
# For this samba server only, on its address: https://HOST:8444 (http :8081).
# usage: inst_samfscon [standalone|ad_member]
#   standalone: sign-in with a local account and its password (NTLM)
#   ad_member:  sign-in with a domain account (Kerberos, realm ZMB_REALM),
#               needs registry shares and SeDiskOperatorPrivilege, see zmb-member
# https://github.com/onlinecrash24/SAMFSCON
inst_samfscon() {
    local mode=${1:-standalone} ip host=${LXC_HOSTNAME:-$(hostname -s)} server extra
    ip=$(lxc_ipv4)
    case $mode in
        standalone)
            server=$ip
            extra="Environment=SAMFSCON_SERVER_HOST=$server
Environment=SAMFSCON_SERVER_MODE=standalone
Environment=SAMFSCON_WORKGROUP=${ZMB_DOMAIN:-WORKGROUP}
Environment=SAMFSCON_ALLOW_STANDALONE=1"
            ;;
        ad_member)
            # Kerberos needs the name the server joined with (cifs/NAME@REALM)
            server=${host,,}.${ZMB_REALM,,}
            samfscon_profiles "$server:ad_member"
            extra="Environment=SAMFSCON_SERVER_HOST=$server
Environment=SAMFSCON_SERVER_MODE=ad_member
Environment=SAMFSCON_WORKGROUP=${ZMB_DOMAIN:-WORKGROUP}
Environment=SAMFSCON_SERVERS_FILE=/etc/samfscon/servers.json
Volume=/etc/samfscon/servers.json:/etc/samfscon/servers.json:ro
AddHost=$server:$ip"
            ;;
        *) echo "inst_samfscon: mode must be standalone or ad_member, not $mode" >&2; return 1 ;;
    esac
    sam_console_quadlet samfscon "$ip" 8444 8081 "$host.${LXC_DOMAIN:-$(hostname -d)}" "$extra"
}

# Writes /etc/samfscon/servers.json, the servers offered at sign-in.
# usage: samfscon_profiles HOST[:MODE] ...
#   MODE ad_member (default; realm ZMB_REALM) or standalone (workgroup ZMB_DOMAIN)
# The realm of a member comes from its profile, not from SAMFSCON_REALM: with
# that variable set, SAMFSCON 0.2.0 fails at every sign-in (settings.dc_hosts).
samfscon_profiles() {
    local entry host mode sep=""
    install -d -m 0755 /etc/samfscon
    {
        echo "["
        for entry in "$@"; do
            host=${entry%%:*}
            mode=ad_member
            [[ $entry == *:* ]] && mode=${entry#*:}
            printf '%s  {"id": "%s", "label": "%s", "host": "%s", "mode": "%s", ' "$sep" "${host//./-}" "$host" "$host" "$mode"
            if [ "$mode" = standalone ]; then
                printf '"workgroup": "%s"}' "${ZMB_DOMAIN:-WORKGROUP}"
            else
                printf '"realm": "%s", "workgroup": "%s"}' "${ZMB_REALM^^}" "${ZMB_DOMAIN^^}"
            fi
            sep=$',\n'
        done
        printf '\n]\n'
    } > /etc/samfscon/servers.json
    chmod 0644 /etc/samfscon/servers.json
}

#### authentik as podman quadlets ####
# The containers of the docker-compose.yml of goauthentik.io as quadlets in
# the network authentik: authentik-postgresql, authentik-server (https 443,
# http 80), authentik-worker. Settings in /etc/authentik/{postgresql,authentik}.env;
# existing files are kept (the secret key must never change), so it can run
# again, e.g. from scripts/authentik-migrate. Data in podman volumes.
# AUTHENTIK_TAG: release line (default 2026.11), patch releases come with
# podman-auto-update.timer.
# usage: inst_authentik_quadlets [db-only]
inst_authentik_quadlets() {
    local tag=${AUTHENTIK_TAG:-2026.11} q=/etc/containers/systemd
    DEBIAN_FRONTEND=noninteractive DEBIAN_PRIORITY=critical apt install -y -o DPkg::options::="--force-confdef" -o DPkg::options::="--force-confold" podman
    install -d -m 0700 /etc/authentik
    if [ ! -f /etc/authentik/postgresql.env ]; then
        local pg_pass
        pg_pass=$(openssl rand -hex 24)
        printf 'POSTGRES_DB=authentik\nPOSTGRES_USER=authentik\nPOSTGRES_PASSWORD=%s\n' "$pg_pass" > /etc/authentik/postgresql.env
        cat << EOF > /etc/authentik/authentik.env
AUTHENTIK_SECRET_KEY=$(openssl rand -hex 32)
AUTHENTIK_POSTGRESQL__HOST=authentik-postgresql
AUTHENTIK_POSTGRESQL__NAME=authentik
AUTHENTIK_POSTGRESQL__USER=authentik
AUTHENTIK_POSTGRESQL__PASSWORD=$pg_pass
AUTHENTIK_DISABLE_UPDATE_CHECK=false
AUTHENTIK_ERROR_REPORTING__ENABLED=false
AUTHENTIK_DISABLE_STARTUP_ANALYTICS=true
AUTHENTIK_AVATARS=initials
AUTHENTIK_EMAIL__HOST=
AUTHENTIK_EMAIL__PORT=
AUTHENTIK_EMAIL__USERNAME=
AUTHENTIK_EMAIL__PASSWORD=
# Use StartTLS
AUTHENTIK_EMAIL__USE_TLS=false
# Use SSL
AUTHENTIK_EMAIL__USE_SSL=false
AUTHENTIK_EMAIL__TIMEOUT=10
# Email address authentik will send from, should have a correct @domain
AUTHENTIK_EMAIL__FROM=
EOF
        chmod 0600 /etc/authentik/*.env
    fi

    install -d -m 0755 "$q"
    cat << 'EOF' > "$q/authentik.network"
# written by the zamba-lxc-toolbox (inst_authentik_quadlets)
[Network]
NetworkName=authentik
EOF
    cat << 'EOF' > "$q/authentik-postgresql.container"
# written by the zamba-lxc-toolbox (inst_authentik_quadlets)
[Unit]
Description=authentik database

[Container]
Image=docker.io/library/postgres:16-alpine
ContainerName=authentik-postgresql
AutoUpdate=registry
Network=authentik.network
EnvironmentFile=/etc/authentik/postgresql.env
Volume=authentik-database:/var/lib/postgresql/data
HealthCmd=pg_isready -d authentik -U authentik
HealthInterval=30s
HealthRetries=5
HealthStartPeriod=20s
HealthTimeout=5s
HealthStartupCmd=pg_isready -d authentik -U authentik
HealthStartupInterval=2s
HealthStartupRetries=60
# the server and the worker start once the database answers
Notify=healthy

[Service]
Restart=always
TimeoutStartSec=900

[Install]
WantedBy=multi-user.target
EOF
    local role
    for role in server worker; do
        {
            cat << EOF
# written by the zamba-lxc-toolbox (inst_authentik_quadlets)
[Unit]
Description=authentik $role
Requires=authentik-postgresql.service
After=authentik-postgresql.service

[Container]
Image=ghcr.io/goauthentik/server:$tag
ContainerName=authentik-$role
AutoUpdate=registry
Network=authentik.network
Exec=$role
EnvironmentFile=/etc/authentik/authentik.env
ShmSize=512m
Volume=authentik-data:/data
Volume=authentik-templates:/templates
EOF
            if [ "$role" = server ]; then
                printf 'PublishPort=80:9000\nPublishPort=443:9443\n'
            else
                # as in the compose file: root, the certificates, and the
                # docker API (here: podman's) for outposts managed by authentik
                printf 'User=root\nVolume=authentik-certs:/certs\nVolume=/run/podman/podman.sock:/var/run/docker.sock\n'
            fi
            cat << 'EOF'

[Service]
Restart=always
TimeoutStartSec=900

[Install]
WantedBy=multi-user.target
EOF
        } > "$q/authentik-$role.container"
    done

    systemctl enable --now podman.socket
    systemctl daemon-reload
    systemctl start authentik-postgresql.service
    # db-only: the caller restores a database before authentik starts
    [ "${1:-}" = db-only ] || systemctl start authentik-server.service authentik-worker.service
    systemctl enable --now podman-auto-update.timer
}

#### zammad as podman quadlets ####
# The services of the docker-compose.yml of zammad (github.com/zammad/
# zammad-docker-compose) as quadlets in the network zammad: postgresql, redis,
# memcached, elasticsearch, init (migrations, search index), railsserver,
# scheduler, websocket, nginx (http on 127.0.0.1:8080) and the daily backup
# (volume zammad-backup). TLS on 443 terminates in the nginx of the container
# (snakeoil certificate). Settings in /etc/zammad/{postgresql,zammad}.env;
# existing files are kept, so it can run again (scripts/zammad-migrate).
# ZAMMAD_VERSION: release line of ghcr.io/zammad/zammad (default 7.3), patch
# releases come with podman-auto-update.timer.
# usage: inst_zammad_quadlets [db-only]
#   db-only: only the database and its neighbours start, the caller restores
#   a database before zammad starts
inst_zammad_quadlets() {
    local version=${ZAMMAD_VERSION:-7.3} es=${ZAMMAD_ES_VERSION:-9.6.0} q=/etc/containers/systemd
    local fqdn=${LXC_HOSTNAME}.${LXC_DOMAIN}
    DEBIAN_FRONTEND=noninteractive DEBIAN_PRIORITY=critical apt install -y -o DPkg::options::="--force-confdef" -o DPkg::options::="--force-confold" podman nginx ssl-cert curl
    install -d -m 0700 /etc/zammad
    if [ ! -f /etc/zammad/zammad.env ]; then
        local pg_pass
        pg_pass=$(openssl rand -hex 24)
        cat << EOF > /etc/zammad/postgresql.env
POSTGRES_USER=postgres
POSTGRES_PASSWORD=$(openssl rand -hex 24)
ZAMMAD_DB=zammad_production
ZAMMAD_DB_USER=zammad
ZAMMAD_DB_PASS=$pg_pass
EOF
        cat << EOF > /etc/zammad/zammad.env
POSTGRESQL_HOST=zammad-postgresql
POSTGRESQL_PORT=5432
POSTGRESQL_DB=zammad_production
POSTGRESQL_USER=zammad
POSTGRESQL_PASS=$pg_pass
POSTGRESQL_OPTIONS=?pool=50
POSTGRESQL_DB_CREATE=false
REDIS_URL=redis://zammad-redis:6379
MEMCACHE_SERVERS=zammad-memcached:11211
ELASTICSEARCH_ENABLED=true
ELASTICSEARCH_SCHEMA=http
ELASTICSEARCH_HOST=zammad-elasticsearch
ELASTICSEARCH_PORT=9200
# the nginx of the container terminates TLS
NGINX_SERVER_SCHEME=https
ZAMMAD_HTTP_TYPE=https
ZAMMAD_FQDN=$fqdn
TZ=${LXC_TIMEZONE:-Europe/Berlin}
# daily backup into the volume zammad-backup
BACKUP_DIR=/var/tmp/zammad
BACKUP_TIME=03:00
HOLD_DAYS=10
EOF
        chmod 0600 /etc/zammad/*.env
    fi
    # creates the role and the database of zammad, as in the compose file:
    # the role is no superuser and owns only its database
    install -d -m 0755 /etc/zammad/initdb
    cat << 'EOF' > /etc/zammad/initdb/10-create-zammad-role.sh
#!/bin/bash
set -o errexit -o pipefail
if [ "${ZAMMAD_DB_USER}" = "${POSTGRES_USER}" ]; then
  echo "ZAMMAD_DB_USER and POSTGRES_USER must differ, the latter is a superuser" >&2
  exit 1
fi
psql --variable ON_ERROR_STOP=1 --username "${POSTGRES_USER}" --dbname "${POSTGRES_DB:-$POSTGRES_USER}" \
     --variable role="${ZAMMAD_DB_USER}" --variable pass="${ZAMMAD_DB_PASS}" --variable db="${ZAMMAD_DB}" << 'EOSQL'
CREATE ROLE :"role" LOGIN PASSWORD :'pass';
CREATE DATABASE :"db" OWNER :"role";
EOSQL
EOF
    chmod 0755 /etc/zammad/initdb/10-create-zammad-role.sh

    install -d -m 0755 "$q"
    cat << 'EOF' > "$q/zammad.network"
# written by the zamba-lxc-toolbox (inst_zammad_quadlets)
[Network]
NetworkName=zammad
EOF

    # zq NAME DESCRIPTION IMAGE AFTER [LINES]: one quadlet of the stack
    zq() {
        local name=$1 desc=$2 image=$3 after=$4 lines=${5:-} unit
        {
            printf '# written by the zamba-lxc-toolbox (inst_zammad_quadlets)\n[Unit]\nDescription=zammad %s\n' "$desc"
            for unit in $after; do
                printf 'Requires=%s.service\nAfter=%s.service\n' "$unit" "$unit"
            done
            printf '\n[Container]\nImage=%s\nContainerName=%s\nAutoUpdate=registry\nNetwork=zammad.network\n' "$image" "$name"
            [ -n "$lines" ] && printf '%s\n' "$lines"
            printf '\n[Service]\nRestart=always\nTimeoutStartSec=900\n\n[Install]\nWantedBy=multi-user.target\n'
        } > "$q/$name.container"
    }
    local app="ghcr.io/zammad/zammad:$version"
    local app_env="EnvironmentFile=/etc/zammad/zammad.env
RunInit=true
Volume=zammad-storage:/opt/zammad/storage
Volume=zammad-backup:/var/tmp/zammad:ro"
    local deps="zammad-postgresql zammad-redis zammad-memcached zammad-elasticsearch"

    zq zammad-postgresql database docker.io/library/postgres:17-alpine "" \
"EnvironmentFile=/etc/zammad/postgresql.env
Exec=postgres -c max_connections=200
ShmSize=256m
Volume=zammad-postgresql:/var/lib/postgresql/data
Volume=/etc/zammad/initdb:/docker-entrypoint-initdb.d:ro
HealthCmd=psql -h 127.0.0.1 -U zammad -d zammad_production -qAtc 'SELECT 1'
HealthInterval=30s
HealthRetries=5
HealthTimeout=5s
HealthStartupCmd=psql -h 127.0.0.1 -U zammad -d zammad_production -qAtc 'SELECT 1'
HealthStartupInterval=2s
HealthStartupRetries=150
Notify=healthy"
    zq zammad-redis cache docker.io/library/redis:8-alpine "" \
"Volume=zammad-redis:/data
HealthCmd=redis-cli ping
HealthInterval=30s
HealthStartupCmd=redis-cli ping
HealthStartupInterval=2s
HealthStartupRetries=60
Notify=healthy"
    zq zammad-memcached memcached docker.io/library/memcached:1.6-alpine "" \
"Exec=memcached -m 256M
HealthCmd=nc -z 127.0.0.1 11211
HealthInterval=30s
HealthStartupCmd=nc -z 127.0.0.1 11211
HealthStartupInterval=2s
HealthStartupRetries=60
Notify=healthy"
    # single-node: no bootstrap checks (vm.max_map_count cannot be raised in
    # a container); no mmap for the same reason
    zq zammad-elasticsearch "search index" "docker.io/library/elasticsearch:$es" "" \
"Environment=discovery.type=single-node
Environment=xpack.security.enabled=false
Environment=node.store.allow_mmap=false
Environment=\"ES_JAVA_OPTS=${ZAMMAD_ES_JAVA_OPTS:--Xms1g -Xmx1g}\"
Volume=zammad-elasticsearch:/usr/share/elasticsearch/data
HealthCmd=curl -sf http://127.0.0.1:9200/_cluster/health
HealthInterval=30s
HealthStartupCmd=curl -sf http://127.0.0.1:9200/_cluster/health
HealthStartupInterval=5s
HealthStartupRetries=120
Notify=healthy"
    # init: database migrations and search index, then it ends
    zq zammad-init "init (migrations, search index)" "$app" "$deps" \
"$app_env
Exec=zammad-init
User=0:0"
    sed -i 's/^Restart=always$/Type=oneshot\nRemainAfterExit=yes/' "$q/zammad-init.container"
    zq zammad-railsserver "rails server" "$app" "$deps zammad-init" \
"$app_env
Exec=zammad-railsserver
HealthCmd=curl -sf http://127.0.0.1:3000
HealthInterval=30s
HealthStartupCmd=curl -sf http://127.0.0.1:3000
HealthStartupInterval=5s
HealthStartupRetries=120
Notify=healthy"
    zq zammad-scheduler scheduler "$app" "$deps zammad-init" "$app_env
Exec=zammad-scheduler"
    zq zammad-websocket websocket "$app" "$deps zammad-init" "$app_env
Exec=zammad-websocket"
    zq zammad-nginx "nginx (http on 127.0.0.1:8080)" "$app" "zammad-railsserver zammad-websocket" \
"EnvironmentFile=/etc/zammad/zammad.env
Exec=zammad-nginx
PublishPort=127.0.0.1:8080:8080"
    zq zammad-backup backup "$app" "$deps zammad-init" \
"EnvironmentFile=/etc/zammad/zammad.env
RunInit=true
Exec=zammad-backup
User=0:0
Volume=zammad-storage:/opt/zammad/storage
Volume=zammad-backup:/var/tmp/zammad"
    unset -f zq

    # TLS in front of the nginx of zammad, websockets included
    [ -f /etc/nginx/dhparam.pem ] || generate_dhparam
    rm -f /etc/nginx/sites-enabled/default
    cat << EOF > /etc/nginx/sites-available/zammad-podman.conf
# written by the zamba-lxc-toolbox (inst_zammad_quadlets)
server {
    listen 80;
    listen [::]:80;
    server_name $fqdn;
    return 301 https://\$host\$request_uri;
}
server {
    listen 443 ssl;
    listen [::]:443 ssl;
    http2 on;
    server_name $fqdn;
    ssl_certificate /etc/ssl/certs/ssl-cert-snakeoil.pem;
    ssl_certificate_key /etc/ssl/private/ssl-cert-snakeoil.key;
    ssl_dhparam /etc/nginx/dhparam.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    client_max_body_size 50M;
    location / {
        proxy_pass http://127.0.0.1:8080;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;
        proxy_read_timeout 86400;
    }
}
EOF
    ln -sf /etc/nginx/sites-available/zammad-podman.conf /etc/nginx/sites-enabled/zammad-podman.conf

    systemctl daemon-reload
    systemctl start zammad-postgresql.service zammad-redis.service zammad-memcached.service zammad-elasticsearch.service
    if [ "${1:-}" != db-only ]; then
        systemctl start zammad-init.service
        systemctl start zammad-railsserver.service zammad-scheduler.service zammad-websocket.service zammad-nginx.service zammad-backup.service
    fi
    nginx -t && systemctl reload-or-restart nginx
    systemctl enable --now podman-auto-update.timer
}

#### Sysvol sync of a samba DC joined to a Windows domain ####
# Mirrors the folder of the realm in the sysvol share of a Windows DC to the
# local sysvol, every 15 minutes (sysvol-sync.timer).
# Reads the share over SMB with Kerberos as the machine account of this DC:
# no stored password, no CIFS mount (works without keyctl and in unprivileged
# containers). The files are fetched into a mirror folder first; the local
# sysvol is only changed if that worked and looks like a sysvol.
# Uses SYSVOL_SOURCE (default: //$LXC_DNS/sysvol); an IP address is resolved
# to the name of the DC (Kerberos needs the name). The realm is read from
# /etc/samba/smb.conf at runtime, unless REALM is set in /etc/default/sysvol-sync.
inst_sysvol_sync() {
    cat << EOF > /etc/default/sysvol-sync
# Settings of /usr/local/bin/sysvol-sync
SOURCE=${SYSVOL_SOURCE:-//${LXC_DNS}/sysvol}
# copy of the sysvol of the source DC, the local sysvol is mirrored from it
MIRROR=/var/lib/sysvol-sync/mirror
# realm of the domain, empty: read from /etc/samba/smb.conf
REALM=
EOF

    install -d -m 0700 /var/lib/sysvol-sync
    cat << 'EOF' > /usr/local/lib/sysvol-sync-fetch
#!/usr/bin/python3
# sysvol-sync-fetch //SERVER/SHARE REALM MIRROR
# Copies the folder of the realm in the share to MIRROR (incremental: size and
# modification time), with Kerberos as the machine account of this DC.
import os, shutil, socket, sys
from samba import credentials, param
from samba.samba3 import libsmb_samba_internal as libsmb

src, realm, mirror = sys.argv[1:4]
server, share = src.lstrip("/").split("/", 1)
lp = param.LoadParm()
lp.load_default()
creds = credentials.Credentials()
creds.guess(lp)
creds.set_machine_account(lp)
creds.set_kerberos_state(credentials.MUST_USE_KERBEROS)

try:
    socket.inet_aton(server)
    is_ip = True
except OSError:
    is_ip = ":" in server
if is_ip:
    # Kerberos needs the name of the DC: ask the DC itself (CLDAP)
    from samba.net import Net
    from samba.dcerpc import nbt
    info = Net(creds, lp).finddc(address=server, flags=nbt.NBT_SERVER_DS)
    print(f"{server} is {info.pdc_dns_name}")
    server = info.pdc_dns_name

ATTRS = (libsmb.FILE_ATTRIBUTE_SYSTEM | libsmb.FILE_ATTRIBUTE_DIRECTORY
         | libsmb.FILE_ATTRIBUTE_ARCHIVE | libsmb.FILE_ATTRIBUTE_HIDDEN
         | libsmb.FILE_ATTRIBUTE_READONLY)
conn = libsmb.Conn(server, share, lp, creds)


def entries(path):
    return [e for e in conn.list(path, attribs=ATTRS) if e["name"] not in (".", "..")]


# Windows keeps the case of the domain name given at the first promotion
# (e.g. EXAMPLE.LOCAL), samba always uses lower case
top = [e["name"] for e in entries("") if e["attrib"] & libsmb.FILE_ATTRIBUTE_DIRECTORY
       and e["name"].lower() == realm.lower()]
if not top:
    sys.exit(f"no folder {realm} in {src}")
names = {e["name"] for e in entries(top[0])}
if "Policies" not in names:
    if any(n.lower() == "policies" for n in names):
        sys.exit(f"{src}/{top[0]} has its Policies folder in a different case, samba needs \"Policies\"")
    sys.exit(f"no folder Policies in {src}/{top[0]}")

copied = deleted = 0


def sync(remote, local):
    global copied, deleted
    os.makedirs(local, exist_ok=True)
    seen = set()
    for e in entries(remote):
        name, r, l = e["name"], remote + "\\" + e["name"], os.path.join(local, e["name"])
        if e.get("reparse_tag"):
            print(f"skipping reparse point {r}", file=sys.stderr)
            continue
        seen.add(name)
        if e["attrib"] & libsmb.FILE_ATTRIBUTE_DIRECTORY:
            if os.path.lexists(l) and not os.path.isdir(l):
                os.unlink(l)
            sync(r, l)
            continue
        if os.path.isdir(l) and not os.path.islink(l):
            shutil.rmtree(l)
        try:
            st = os.lstat(l)
            if st.st_size == e["size"] and int(st.st_mtime) == e["mtime"]:
                continue
        except FileNotFoundError:
            pass
        tmp = os.path.join(local, ".sysvol-sync.tmp")
        with open(tmp, "wb") as f:
            f.write(conn.loadfile(r))
        os.utime(tmp, (e["mtime"], e["mtime"]))
        os.replace(tmp, l)
        copied += 1
    for name in os.listdir(local):
        if name not in seen:
            p = os.path.join(local, name)
            if os.path.isdir(p) and not os.path.islink(p):
                shutil.rmtree(p)
            else:
                os.unlink(p)
            deleted += 1


sync(top[0], mirror)
print(f"{src}/{top[0]}: {copied} files copied, {deleted} removed")
EOF
    chmod 0750 /usr/local/lib/sysvol-sync-fetch

    cat << 'EOF' > /usr/local/bin/sysvol-sync
#!/bin/bash
# Mirrors the sysvol folder of the realm from a Windows DC to this samba DC.
# Stops without touching the local sysvol, if the source cannot be read
# completely or does not look like a sysvol (no folder Policies).
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
set -euo pipefail
. /etc/default/sysvol-sync

die () {
  echo "sysvol-sync: $*" >&2
  exit 1
}

exec 9> /run/sysvol-sync.lock
if ! flock -n 9; then
  echo "sysvol-sync: another sync is running, skipping" >&2
  exit 0
fi

realm=${REALM:-$(awk -F '=' '/^[[:space:]]*realm[[:space:]]*=/ { gsub(/[[:space:]]/, "", $2); print $2; exit }' /etc/samba/smb.conf)}
[ -n "$realm" ] || die "no realm in /etc/samba/smb.conf and none in /etc/default/sysvol-sync"

# own ticket cache: the machine account must not replace the ticket of root
KRB5CCNAME=MEMORY:sysvol-sync timeout 20m /usr/local/lib/sysvol-sync-fetch "$SOURCE" "$realm" "$MIRROR" \
  || die "cannot read $SOURCE, local sysvol left unchanged"
[ -d "$MIRROR/Policies" ] || die "no folder Policies in $MIRROR, local sysvol left unchanged"

dst=/var/lib/samba/sysvol/${realm,,}
mkdir -p "$dst"
rc=0
rsync -rlt --delete-after --exclude=.DS_Store "$MIRROR/" "$dst/" || rc=$?

# also after a partial sync: the files copied need their ACLs
if ! samba-tool ntacl sysvolcheck > /dev/null 2>&1 ; then
  samba-tool ntacl sysvolreset || rc=1
fi
exit "$rc"
EOF
    chmod 0750 /usr/local/bin/sysvol-sync

    cat << EOF > /etc/systemd/system/sysvol-sync.service
[Unit]
Description=Mirror the sysvol of the Windows DC
After=network-online.target samba-ad-dc.service
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/sysvol-sync
TimeoutStartSec=30min
EOF

    cat << EOF > /etc/systemd/system/sysvol-sync.timer
[Unit]
Description=Mirror the sysvol of the Windows DC every 15 minutes

[Timer]
OnBootSec=5min
OnUnitActiveSec=15min

[Install]
WantedBy=timers.target
EOF

    # replaced: the old cron job, the CIFS mount and the stored admin password
    rm -f /etc/cron.d/sysvol-sync
    sed -i '\|[[:space:]]/mnt/sysvol[[:space:]]|d' /etc/fstab
    if mountpoint -q /mnt/sysvol 2> /dev/null; then
        umount /mnt/sysvol || true
    fi

    systemctl daemon-reload
    # a failed first sync must not stop the setup of the DC: the timer retries
    if /usr/local/bin/sysvol-sync; then
        rm -f /root/.smbcredentials
    else
        echo "WARNING: first sysvol sync failed, sysvol-sync.timer retries every 15 minutes (journalctl -u sysvol-sync)" >&2
    fi
    systemctl enable --now sysvol-sync.timer
}

#### Find a Checkmk release ####
# Prints "VERSION FILE SHA256" of a checkmk release for this Debian release.
# First parameter is the edition (community, pro, ultimate, ultimatemt - legacy names like raw are accepted)
# Second parameter is the version (optional):
#   empty     = latest stable release
#   2.4 / 2.4.0 = latest patch release of branch 2.4.0
#   2.4.0p18    = exactly this release (checksum is only available for the latest patch release of a branch)
# SHA256 is "-" when checkmk publishes no checksum for the release.
cmk_find_release() {
    local cmk_edition cmk_version cmk_branch cmk_os cmk_release cmk_latest cmk_file cmk_sha256
    case "${1}" in
        raw|cre|community)      cmk_edition=community ;;
        enterprise|cee|pro)     cmk_edition=pro ;;
        cloud|cce|ultimate)     cmk_edition=ultimate ;;
        managed|cme|ultimatemt) cmk_edition=ultimatemt ;;
        *) echo "❌ Unknown checkmk edition '${1}'." >&2; return 1 ;;
    esac
    cmk_version=${2:-}
    # short branch notation: 2.4 -> 2.4.0
    if [[ "${cmk_version}" =~ ^[0-9]+\.[0-9]+$ ]]; then
        cmk_version="${cmk_version}.0"
    fi
    cmk_branch=$(grep -oE '^[0-9]+\.[0-9]+\.[0-9]+' <<< "${cmk_version}" || true)
    cmk_os=$(lsb_release -cs)

    cmk_release=$(curl -fsSL https://download.checkmk.com/stable_downloads.json | jq -r \
        --arg ed "${cmk_edition}" --arg os "${cmk_os}" --arg branch "${cmk_branch}" '
        .checkmk | to_entries
        | map(select(.value.editions[$ed][$os] != null))
        | map(select(if $branch == "" then .value.class == "stable" else .key == $branch end))
        | sort_by(.key | split(".") | map(tonumber)) | last // empty
        | [.value.version, .value.editions[$ed][$os][]] | @tsv') || true
    if [ -z "${cmk_release}" ]; then
        echo "❌ No checkmk release found for edition '${cmk_edition}', version '${cmk_version:-latest}' on ${cmk_os}." >&2
        return 1
    fi
    read -r cmk_latest cmk_file cmk_sha256 <<< "${cmk_release}"

    if [ -z "${cmk_version}" ] || [ "${cmk_version}" == "${cmk_branch}" ]; then
        cmk_version=${cmk_latest}
    elif [ "${cmk_version}" != "${cmk_latest}" ]; then
        # older patch release: same file name scheme as the latest one of this branch, but no checksum
        cmk_file=${cmk_file/${cmk_latest}/${cmk_version}}
        cmk_sha256=""
    fi
    echo "${cmk_version} ${cmk_file} ${cmk_sha256:--}"
}

#### Download and install Checkmk ####
# Parameters: see cmk_find_release
inst_checkmk() {
    local cmk_release cmk_version cmk_file cmk_sha256
    cmk_release=$(cmk_find_release "${1}" "${2:-}") || exit 1
    read -r cmk_version cmk_file cmk_sha256 <<< "${cmk_release}"

    echo "Downloading checkmk ${cmk_version} (${cmk_file})..."
    if ! curl -fsSL -o "/tmp/${cmk_file}" "https://download.checkmk.com/checkmk/${cmk_version}/${cmk_file}"; then
        echo "❌ Download of checkmk ${cmk_version} failed."
        exit 1
    fi
    if [ "${cmk_sha256}" != "-" ]; then
        if ! echo "${cmk_sha256}  /tmp/${cmk_file}" | sha256sum -c -; then
            echo "❌ Checksum of checkmk ${cmk_version} does not match."
            rm -f "/tmp/${cmk_file}"
            exit 1
        fi
    else
        echo "⚠️ No checksum available for checkmk ${cmk_version}, skipping verification."
    fi
    DEBIAN_FRONTEND=noninteractive DEBIAN_PRIORITY=critical apt -y -qq install "/tmp/${cmk_file}"
    rm -f "/tmp/${cmk_file}"
}

#### Automatic Checkmk patch updates ####
# Installs /usr/local/sbin/cmk-update with a daily systemd timer. The timer is
# only enabled with CMK_AUTO_UPDATE=1; without it, cmk-update can still be run
# by hand or the timer enabled later: systemctl enable --now cmk-update.timer
# Only patch releases of a site's branch are installed (e.g. 2.4.0p18 -> p19):
# major releases have to be upgraded one after another and checked by hand.
inst_cmk_autoupdate() {
    cat << EOF > /etc/default/cmk-update
# Settings of /usr/local/sbin/cmk-update
CMK_EDITION=${CMK_EDITION}
# Each site is backed up here before its update (only the latest backup is kept)
BACKUP_DIR=/opt/cmk-update-backup
EOF

    {
        cat << 'EOF'
#!/bin/bash
# Installs the newest patch release of each site's checkmk branch and updates
# the site. Every site is backed up first and restored from the backup if it
# does not come up again; a release that was rolled back is not retried.
# usage: cmk-update [--force]    --force retries releases that were rolled back
set -euo pipefail
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

. /etc/default/cmk-update
STATE=/var/lib/cmk-update

log() { echo "cmk-update: $*"; logger -t cmk-update -- "$*" 2> /dev/null || true; }

EOF
        declare -f cmk_find_release inst_checkmk
        cat << 'EOF'

# A site is healthy when all its services run and its own apache serves the
# login page (asked directly, the system apache may redirect other sites).
site_healthy() {
    local site=$1 url port _
    port=$(omd config "$site" show APACHE_TCP_PORT 2> /dev/null || true)
    url="http://127.0.0.1:${port}/${site}/check_mk/login.py"
    if [ -n "${CMK_UPDATE_HEALTH_URL:-}" ]; then
        # shellcheck disable=SC2059
        url=$(printf "$CMK_UPDATE_HEALTH_URL" "$site")
    fi
    for _ in $(seq 1 60); do
        if omd status --bare "$site" 2> /dev/null | grep -qx 'OVERALL 0' \
            && [ "$(curl -sk -o /dev/null -w '%{http_code}' --max-time 5 "$url")" = 200 ]; then
            return 0
        fi
        sleep 2
    done
    return 1
}

force=0
[ "${1:-}" = "--force" ] && force=1

mkdir -p "$STATE" "$BACKUP_DIR"
chmod 700 "$STATE" "$BACKUP_DIR"
exec 9> "$STATE/lock"
flock -n 9 || { log "already running"; exit 0; }
touch "$STATE/failed"

rc=0
newest=$(cmk_find_release "$CMK_EDITION" "" | cut -d' ' -f1) || newest=""

for site in $(omd sites --bare); do
    current=$(omd version --bare "$site")      # e.g. 2.4.0p18.cre
    branch=$(grep -oE '^[0-9]+\.[0-9]+\.[0-9]+' <<< "$current")
    cur_ver=$(grep -oE '^[0-9]+\.[0-9]+\.[0-9]+(p[0-9]+)?' <<< "$current")

    if ! release=$(cmk_find_release "$CMK_EDITION" "$branch"); then
        log "ERROR: no checkmk release found for site $site (branch $branch)"
        rc=1
        continue
    fi
    latest=${release%% *}

    if [ "$latest" = "$cur_ver" ]; then
        if [ -n "$newest" ] && [[ "$newest" != "$branch"* ]]; then
            log "site $site is up to date on $cur_ver; checkmk $newest is available, a major upgrade has to be done by hand"
        fi
        continue
    fi
    if [ "$force" -eq 0 ] && grep -qx "$site $latest" "$STATE/failed"; then
        log "skipping $latest for site $site, it was rolled back before (use --force to retry)"
        continue
    fi

    if ! omd versions --bare | grep -q "^${latest}\."; then
        if ! ( inst_checkmk "$CMK_EDITION" "$latest" ); then
            log "ERROR: installing checkmk $latest failed"
            rc=1
            continue
        fi
    fi
    target=$(omd versions --bare | grep -m1 "^${latest}\.")

    # the backup needs about the size of the site
    need=$(du -sxk "/omd/sites/$site" | cut -f1)
    avail=$(df -Pk "$BACKUP_DIR" | awk 'NR == 2 { print $4 }')
    if [ "$avail" -lt $(( need * 12 / 10 )) ]; then
        log "ERROR: not enough space in $BACKUP_DIR to back up site $site before the update"
        rc=1
        continue
    fi

    backup="$BACKUP_DIR/$site-$cur_ver.tar.gz"
    log "updating site $site from $cur_ver to $latest (backup: $backup)"
    omd stop "$site" || true
    rm -f "$BACKUP_DIR/$site-"*.tar.gz
    if ! omd backup "$site" "$backup"; then
        log "ERROR: backup of site $site failed, not updating it"
        omd start "$site" || true
        rc=1
        continue
    fi

    if omd -f -V "$target" update --conflict=install "$site" && omd start "$site" && site_healthy "$site"; then
        log "site $site updated from $cur_ver to $latest"
        sed -i "/^$site /d" "$STATE/failed"
    else
        log "ERROR: site $site does not work with $latest, restoring $cur_ver from $backup"
        omd stop "$site" || true
        omd -f restore --reuse --kill "$site" "$backup" || log "ERROR: restore of site $site failed, see $backup"
        omd start "$site" || true
        grep -qx "$site $latest" "$STATE/failed" || echo "$site $latest" >> "$STATE/failed"
        rc=1
    fi
done

omd cleanup > /dev/null 2>&1 || true
exit $rc
EOF
    } > /usr/local/sbin/cmk-update
    chmod 0750 /usr/local/sbin/cmk-update

    cat << EOF > /etc/systemd/system/cmk-update.service
[Unit]
Description=Install checkmk patch releases and update the sites
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/cmk-update
EOF

    cat << EOF > /etc/systemd/system/cmk-update.timer
[Unit]
Description=Daily checkmk patch update

[Timer]
OnCalendar=*-*-* 04:00
RandomizedDelaySec=1h
Persistent=true

[Install]
WantedBy=timers.target
EOF
    systemctl daemon-reload
    if [ "${CMK_AUTO_UPDATE:-1}" -eq 1 ]; then
        systemctl enable --now cmk-update.timer
    fi
}
