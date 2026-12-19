#!/bin/bash

# Authors:
# (C) 2021 Idea an concept by Christian Zengel <christian@sysops.de>
# (C) 2021 Script design and prototype by Markus Helmke <m.helmke@nettwarker.de>
# (C) 2021 Script rework and documentation by Thorsten Spille <thorsten@spille-edv.de>

set -euo pipefail

source /root/functions.sh
source /root/zamba.conf
source /root/constants-service.conf

# echo "deb http://deb.debian.org/debian/ bookworm-backports main contrib" >> /etc/apt/sources.list

# update packages
apt update
DEBIAN_FRONTEND=noninteractive DEBIAN_PRIORITY=critical apt -y -qq dist-upgrade
# install required packages
DEBIAN_FRONTEND=noninteractive DEBIAN_PRIORITY=critical apt install -y -o DPkg::options::="--force-confdef" -o DPkg::options::="--force-confold" $LXC_TOOLSET ntpsec-ntpdate rpl net-tools dnsutils chrony sipcalc
# DEBIAN_FRONTEND=noninteractive DEBIAN_PRIORITY=critical apt install -t bookworm-backports -y -o DPkg::options::="--force-confdef" -o DPkg::options::="--force-confold" acl attr samba smbclient winbind libpam-winbind libnss-winbind krb5-user samba-dsdb-modules samba-vfs-modules lmdb-utils rsync cifs-utils
DEBIAN_FRONTEND=noninteractive DEBIAN_PRIORITY=critical apt install -y -o DPkg::options::="--force-confdef" -o DPkg::options::="--force-confold" acl attr samba samba-ad-dc smbclient winbind libpam-winbind libnss-winbind krb5-user samba-dsdb-modules samba-vfs-modules lmdb-utils rsync cifs-utils ldb-tools ldap-utils

mkdir -p /etc/chrony/conf.d
mkdir -p /etc/systemd/system/chrony.service.d

cat << EOF > /etc/default/chrony
# This is a configuration file for /etc/init.d/chrony and
# /lib/systemd/system/chrony.service; it allows you to pass various options to
# the chrony daemon without editing the init script or service file.

# Options to pass to chrony.
DAEMON_OPTS="-x -F 1"
EOF

cat << EOF > /etc/systemd/system/chrony.service.d/override.conf
[Unit]
ConditionCapability=
EOF

cat << EOF > /etc/chrony/conf.d/samba.conf
server de.pool.ntp.org iburst
server europe.pool.ntp.org iburst
allow $(sipcalc ${LXC_IP} | grep -m1 "Network address" | rev | cut -d' ' -f1 | rev)/$(sipcalc ${LXC_IP} | grep -m1 "Network mask (bits)" | rev | cut -d' ' -f1 | rev)
ntpsigndsocket /var/lib/samba/ntp_signd
EOF

mv /etc/krb5.conf /etc/krb5.conf.bak
cat > /etc/krb5.conf <<EOF
[libdefaults]
	default_realm = $ZMB_REALM
	ticket_lifetime = 600
	dns_lookup_realm = true
	dns_lookup_kdc = true
	renew_lifetime = 7d
EOF

# stop + disable samba services and remove default config
systemctl disable --now smbd nmbd winbind > /dev/null 2>&1
rm -f /etc/samba/smb.conf

echo "fixing samba service to wait for lxc being online"

install -d -m 0755 /etc/systemd/system/samba-ad-dc.service.d

cat <<'EOF' > /etc/systemd/system/samba-ad-dc.service.d/wait-net.conf
[Unit]
After=networking.service
Wants=networking.service

[Service]
# Wait up to 30s for eth0 to get an IPv4 address
ExecStartPre=/bin/sh -c 'for i in $(seq 1 30); do ip -4 addr show dev eth0 scope global | grep -q inet && exit 0; sleep 1; done; echo "Network not ready" >&2; exit 1'

Restart=on-failure
RestartSec=3
EOF

systemctl daemon-reload

printf '%s\n' "$ZMB_ADMIN_PASS" | kinit "$ZMB_ADMIN_USER@$ZMB_REALM"
# samba runs at 2008_R2 unless told otherwise: a DC below the domain level
# can join, but cannot take over the FSMO roles (zmb-ad-takeover)
dom_level=$(ldapsearch -x -LLL -H "ldap://$LXC_DNS" -s base -b "" domainFunctionality | awk '/^domainFunctionality:/ { print $2 }')
case ${dom_level:-} in
  ""|[0-4]) ad_dc_level="" ;;
  5) ad_dc_level=2012 ;;
  6) ad_dc_level=2012_R2 ;;
  7) ad_dc_level=2016 ;;
  *) echo "The domain runs at functional level $dom_level (above 2016): samba cannot join it as DC." >&2
     exit 1 ;;
esac
join_opts=()
if [ -n "$ad_dc_level" ]; then
  echo "Domain functional level $ad_dc_level: joining with ad dc functional level = $ad_dc_level"
  join_opts=(--option="ad dc functional level = $ad_dc_level")
fi

samba-tool domain join "$ZMB_REALM" DC --use-kerberos=required --backend-store=mdb --option="idmap_ldb:use rfc2307 = yes" "${join_opts[@]}"

# keep the options of the join in smb.conf
if ! grep -qiE '^[[:space:]]*idmap_ldb:use rfc2307' /etc/samba/smb.conf; then
  sed -i "/^\[global\]/a \\\tidmap_ldb:use rfc2307 = yes" /etc/samba/smb.conf
fi
if [ -n "$ad_dc_level" ] && ! grep -qiE '^[[:space:]]*ad dc functional level' /etc/samba/smb.conf; then
  sed -i "/^\[global\]/a \\\tad dc functional level = $ad_dc_level" /etc/samba/smb.conf
fi


rm /etc/krb5.conf
ln -sf /var/lib/samba/private/krb5.conf /etc/krb5.conf

# mirror the sysvol of the Windows DC now and every 15 minutes, with
# Kerberos as the machine account of this DC
SYSVOL_SOURCE="//$LXC_DNS/sysvol"
inst_sysvol_sync

ssh-keygen -q -f "$HOME/.ssh/id_rsa" -N "" -b 4096

zmb_dc_services
systemctl unmask samba-ad-dc
systemctl enable samba-ad-dc
systemctl restart samba-ad-dc
systemctl restart chrony

chmod +x /usr/bin/create-service-account

# configure ad backup
inst_smb_backup

# root = domain administrator, hardening (ZMB_HARDENING)
zmb_finish

# from functional level 2012 on Windows clients need a policy to get their
# time from a samba DC: only a hint, it changes the whole domain
/usr/local/sbin/zmb-ad-timesync-gpo --check || true
