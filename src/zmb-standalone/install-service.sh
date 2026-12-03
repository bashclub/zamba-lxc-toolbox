#!/bin/bash

# Authors:
# (C) 2021 Idea an concept by Christian Zengel <christian@sysops.de>
# (C) 2021 Script design and prototype by Markus Helmke <m.helmke@nettwarker.de>
# (C) 2021 Script rework and documentation by Thorsten Spille <thorsten@spille-edv.de>

set -euo pipefail

source /root/functions.sh
source /root/zamba.conf
source /root/constants-service.conf

# Rights model: Windows ACLs (NT ACLs in xattrs), mapped by samba onto POSIX
# ACLs, so SMB, NFS and local access see the same rights. The shares belong
# to root and the local admin group (BUILTIN\Administrators in the ACL
# editors of Windows), whose members work on the shares like
# the Administrators of Windows: they may change owner and ACLs of every file
# (admin users; without it, an admin cannot change the ACL of a file another
# user created), and manage shares and accounts remotely
# (SeDiskOperatorPrivilege, SeAddUsersPrivilege), e.g. with the Windows
# Explorer, the Computer Management or SAMFSCON.

ADMIN=${ZMB_ADMIN_USER,,}
ADMIN_GROUP=${ZMB_ADMIN_GROUP:-smbadmins}

apt update
DEBIAN_FRONTEND=noninteractive DEBIAN_PRIORITY=critical apt install -y -o DPkg::options::="--force-confdef" -o DPkg::options::="--force-confold" acl attr samba samba-common-bin samba-vfs-modules smbclient wsdd2

groupadd -f "$ADMIN_GROUP"
if ! id "$ADMIN" > /dev/null 2>&1; then
  useradd --comment "Zamba fileserver admin" --create-home --shell /bin/bash "$ADMIN"
fi
usermod -aG "$ADMIN_GROUP,sudo" "$ADMIN"
printf '%s:%s\n' "$ADMIN" "$ZMB_ADMIN_PASS" | chpasswd
printf '%s\n%s\n' "$ZMB_ADMIN_PASS" "$ZMB_ADMIN_PASS" | smbpasswd -s -a "$ADMIN"

# the shares live in the registry, so that they can be managed remotely
cat << 'SMBCONF' > /etc/samba/smb.conf
[global]
	registry shares = yes
	include = registry
SMBCONF

cat << TEMPLATE > /etc/samba/import.template
[global]
	workgroup = ${ZMB_DOMAIN:-WORKGROUP}
	server role = standalone server
	server string = %h server
	log file = /var/log/samba/log.%m
	max log size = 1000
	logging = file
	panic action = /usr/share/samba/panic-action %d

	obey pam restrictions = yes
	# the samba password only: the old passwd chat does not match the PAM of
	# debian 13, every password change over SMB failed (also creating users)
	unix password sync = no
	map to guest = never
	restrict anonymous = 2

	load printers = no
	printcap name = /dev/null
	printing = bsd
	disable spoolss = yes

	vfs objects = shadow_copy2 acl_xattr catia fruit streams_xattr
	map acl inherit = yes
	inherit acls = yes
	admin users = @${ADMIN_GROUP}

	add user script = /usr/sbin/useradd --no-create-home --shell /usr/sbin/nologin %u
	delete user script = /usr/sbin/userdel %u
	add group script = /usr/sbin/groupadd %g
	delete group script = /usr/sbin/groupdel %g
	add user to group script = /usr/sbin/usermod -aG %g %u
	delete user from group script = /usr/bin/gpasswd -d %u %g
	set primary group script = /usr/sbin/usermod -g %g %u

	shadow: snapdir = .zfs/snapshot
	shadow: sort = desc
	shadow: format = -%Y-%m-%d-%H%M
	shadow: snapprefix = ^zfs-auto-snap_\(frequent\)\{0,1\}\(hourly\)\{0,1\}\(daily\)\{0,1\}\(weekly\)\{0,1\}\(monthly\)\{0,1\}\(backup\)\{0,1\}\(manual\)\{0,1\}
	shadow: delimiter = -20
	fruit:encoding = native
	fruit:metadata = stream
	fruit:zero_file_id = yes
	fruit:nfs_aces = no
TEMPLATE
net conf import /etc/samba/import.template

IFS=',' read -r -a ZMB_SHARES_ARRAY <<< "$ZMB_SHARES"
for ZMB_SHARE in "${ZMB_SHARES_ARRAY[@]}"; do
  share_path="/$LXC_SHAREFS_MOUNTPOINT/$ZMB_SHARE"
  install -d -m 2770 -o root -g "$ADMIN_GROUP" "$share_path"
  # new files and folders: full access for the admin group, nothing for
  # others; further rights are given as Windows ACLs
  setfacl -m "g:$ADMIN_GROUP:rwx,d:u::rwx,d:g::rwx,d:g:$ADMIN_GROUP:rwx,d:o::---" "$share_path"
  if ! net conf showshare "$ZMB_SHARE" > /dev/null 2>&1; then
    net conf addshare "$ZMB_SHARE" "$share_path" writeable=y guest_ok=n "Zamba share $ZMB_SHARE"
  fi
done

# the admin group is BUILTIN\Administrators of this server, as on Windows:
# only that group may change the share definitions in the registry (as a
# group of its own, it could add shares, but not delete them)
if ! net groupmap list sid=S-1-5-32-544 2> /dev/null | grep -q .; then
  net groupmap add sid=S-1-5-32-544 unixgroup="$ADMIN_GROUP" type=builtin ntgroup=Administrators
fi
net sam rights grant 'BUILTIN\Administrators' SeDiskOperatorPrivilege SeAddUsersPrivilege

systemctl restart smbd nmbd wsdd2

# web console for shares, permissions, sessions and accounts
if [ "${ZMB_SAMFSCON:-1}" = 1 ]; then
  inst_samfscon
fi

if [ "${ZMB_HARDENING:-base}" != off ]; then
  /usr/local/sbin/zmb-harden --level "${ZMB_HARDENING:-base}" --yes
fi
