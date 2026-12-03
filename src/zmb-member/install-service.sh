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
cat >> /etc/samba/smb.conf << EOF

	load printers = No
	printcap name = /dev/null
	printing = bsd
	disable spoolss = Yes

EOF

IFS=',' read -r -a ZMB_SHARES_ARRAY <<< "$ZMB_SHARES"
for ZMB_SHARE in "${ZMB_SHARES_ARRAY[@]}" ; do
    cat >> /etc/samba/smb.conf << EOF
[$ZMB_SHARE]
	path = /$LXC_SHAREFS_MOUNTPOINT/$ZMB_SHARE
	read only = No
	create mask = 0660
	directory mask = 0770
	inherit acls = Yes

EOF
done

zmb_member_join
systemctl restart smbd nmbd
wbinfo -u | head -n 5
wbinfo -g | head -n 5

for ZMB_SHARE in "${ZMB_SHARES_ARRAY[@]}"
do
  mkdir -p "/$LXC_SHAREFS_MOUNTPOINT/$ZMB_SHARE"

  # originally 'domain users' was set, added variable for domain admins group, samba wiki recommends separate group e.g. 'unix admins'
  chown "${ZMB_ADMIN_USER@L}":"${ZMB_DOMAIN_ADMINS@L}" "/$LXC_SHAREFS_MOUNTPOINT/$ZMB_SHARE"

  setfacl -Rm u:"${ZMB_ADMIN_USER@L}":rwx,g:"${ZMB_DOMAIN_ADMINS@L}":rwx,o::- "/$LXC_SHAREFS_MOUNTPOINT/$ZMB_SHARE"
  setfacl -Rdm u:"${ZMB_ADMIN_USER@L}":rwx,g:"${ZMB_DOMAIN_ADMINS@L}":rwx,o::- "/$LXC_SHAREFS_MOUNTPOINT/$ZMB_SHARE"
done

systemctl restart smbd nmbd winbind wsdd2

# root = domain administrator, hardening (ZMB_HARDENING)
zmb_finish
