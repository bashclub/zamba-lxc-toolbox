#!/bin/bash

# Authors:
# (C) 2021 Idea an concept by Christian Zengel <christian@sysops.de>
# (C) 2021 Script design and prototype by Markus Helmke <m.helmke@nettwarker.de>
# (C) 2021 Script rework and documentation by Thorsten Spille <thorsten@spille-edv.de>

set -euo pipefail

source /root/functions.sh
source /root/zamba.conf
source /root/constants-service.conf

apt update

DEBIAN_FRONTEND=noninteractive DEBIAN_PRIORITY=critical apt install -y -o DPkg::options::="--force-confdef" -o DPkg::options::="--force-confold" acl samba winbind libpam-winbind libnss-winbind krb5-user krb5-config samba-dsdb-modules samba-vfs-modules wsdd2

zmb_member_conf
# the shares live in the registry (net conf), so that they can be managed
# remotely, e.g. with SAMFSCON or "net rpc conf"; the globals stay here
cat >> /etc/samba/smb.conf << EOF

	load printers = No
	printcap name = /dev/null
	printing = bsd
	disable spoolss = Yes

	registry shares = yes
	include = registry
EOF

zmb_member_join
systemctl restart smbd nmbd
wbinfo -u | head -n 5
wbinfo -g | head -n 5

IFS=',' read -r -a ZMB_SHARES_ARRAY <<< "$ZMB_SHARES"
for ZMB_SHARE in "${ZMB_SHARES_ARRAY[@]}"
do
  share_path="/$LXC_SHAREFS_MOUNTPOINT/$ZMB_SHARE"
  mkdir -p "$share_path"

  # originally 'domain users' was set, added variable for domain admins group, samba wiki recommends separate group e.g. 'unix admins'
  chown "${ZMB_ADMIN_USER@L}":"${ZMB_DOMAIN_ADMINS@L}" "$share_path"

  setfacl -Rm u:"${ZMB_ADMIN_USER@L}":rwx,g:"${ZMB_DOMAIN_ADMINS@L}":rwx,o::- "$share_path"
  setfacl -Rdm u:"${ZMB_ADMIN_USER@L}":rwx,g:"${ZMB_DOMAIN_ADMINS@L}":rwx,o::- "$share_path"

  if ! net conf showshare "$ZMB_SHARE" > /dev/null 2>&1; then
    net conf addshare "$ZMB_SHARE" "$share_path" writeable=y guest_ok=n "Zamba share $ZMB_SHARE"
    net conf setparm "$ZMB_SHARE" "create mask" 0660
    net conf setparm "$ZMB_SHARE" "directory mask" 0770
    net conf setparm "$ZMB_SHARE" "inherit acls" yes
  fi
done

# the domain admins may change the share permissions (SAMFSCON, Computer
# Management of Windows)
zmb_member_grant_disk_operator

systemctl restart smbd nmbd winbind wsdd2

# web console for shares, permissions and sessions, sign-in with a domain
# account (Kerberos)
if [ "${ZMB_SAMFSCON:-1}" = 1 ]; then
  inst_samfscon ad_member
fi

# root = domain administrator, hardening (ZMB_HARDENING)
zmb_finish
