#!/bin/bash
set -euo pipefail

# This script will create and fire up a standard debian buster lxc container on your Proxmox VE.
# On a Proxmox cluster, the script will create the container on the local node, where it's executed.
# The container ID will be automatically assigned by increasing (+1) the highest number of
# existing LXC containers in your environment. If the assigned ID is already taken by a VM
# or no containers exist yet, the script falls back to the ID 100.

# Authors:
# (C) 2021 Idea an concept by Christian Zengel <christian@sysops.de>
# (C) 2021 Script design and prototype by Markus Helmke <m.helmke@nettwarker.de>
# (C) 2021 Script rework and documentation by Thorsten Spille <thorsten@spille-edv.de>

# IMPORTANT NOTE:
# Please adjust th settings in 'zamba.conf' to your needs before running the script

############### ZAMBA INSTALL SCRIPT ###############
prog="$(basename $0)"

usage() {
	cat >&2 <<-EOF
	usage: $prog [-h] [-d] [-i CTID] [-s SERVICE] [-c CFGFILE] [-p]
	  installs a preconfigured lxc container on your proxmox server
    -i CTID      provide a container id instead of auto detection
    -s SERVICE   provide the service name and skip the selection dialog
    -c CFGFILE   use a different config file than 'zamba.conf'
    -p           preserve zamba.conf ans scripts inside container
    -d           Debug mode inside LXC container
    -h           displays this help text
  ---------------------------------------------------------------------------
    (C) 2021     zamba-lxc-toolbox by bashclub (https://github.com/bashclub)
  ---------------------------------------------------------------------------

	EOF
	exit $1
}

ctid=0
service=ask
config=$PWD/conf/zamba.conf
debug=0
preserve_install_scripts=0

while getopts "hi:s:c:dp" opt; do
  case $opt in
    h) usage 0 ;;
    i) ctid=$OPTARG ;;
    s) service=$OPTARG ;;
    c) config=$OPTARG ;;
    p) preserve_install_scripts=1 ;;
    d) debug=1 ;;
    *) usage 1 ;;
  esac
done
shift $((OPTIND-1))

OPTS=$(find src/ -maxdepth 1 -mindepth 1 -type d -exec basename -a {} + | sort -n)

valid=0
if [[ "$service" == "ask" ]]; then
  select svc in $OPTS quit; do
    if [[ "$svc" != "quit" ]]; then
       for line in $OPTS; do
        if [[ "$svc" == "$line" ]]; then
          service=$svc
          echo "Installation of $service selected."
          valid=1
          break
        fi
      done
    else
      echo "Selected 'quit' exiting without action..."
      exit 0
    fi
    if [[ "$valid" == "1" ]]; then
      break
    fi
  done
else
  for line in $OPTS; do
    if [[ "$service" == "$line" ]]; then
      echo "Installation of $service selected."
      valid=1
      break
    fi
  done
fi

if [[ "$valid" != "1" ]]; then
  echo "Invalid option, exiting..."
  usage 1
fi

# Load configuration file
echo "Loading config file '$config'..."
if [ ! -e "$config" ]; then
  echo "Configuration files does not exist"
  exit 1
fi

source "src/functions.sh"

source "$config"

source "$PWD/src/$service/constants-service.conf"

if [[ $service == "zmb-ad-restore" ]]; then
  if find ./ | grep samba-backup*.tar.bz2 ; then
    sambabackup=$(find $PWD/ | grep samba-backup*.tar.bz2 | tail -1)
  else
    echo "No samba backup found in $PWD. Please place a samba online backup into $PWD. Canceling..."
    exit 1
  fi
fi

if [ $LXC_MEM -lt $LXC_MEM_MIN ]; then
  LXC_MEM=$LXC_MEM_MIN
fi


# Check is the newest template available, else download it.
pveam update
TMPL_NAME=$(pveam available --section system | grep $(dpkg --print-architecture) | grep $LXC_TEMPLATE_VERSION | tail -1 | cut -d' ' -f11)
pveam download $LXC_TEMPLATE_STORAGE $TMPL_NAME

if [ $ctid -gt 99 ]; then
  LXC_CHK=$ctid
else
  # Get next free LXC-number: highest container id on this node + 1
  # (skip the header line of `pct list`, there may be no container yet)
  last_ct=$(pct list | awk 'NR > 1 { print $1 }' | sort -n | tail -1)
  LXC_CHK=$(( ${last_ct:-0} + 1 ))
fi

# Fall back to the next free id of the cluster if the id is below 100 or
# already used by a VM or container on any node of the cluster
if [ $LXC_CHK -lt 100 ] || compgen -G "/etc/pve/nodes/*/qemu-server/$LXC_CHK.conf" > /dev/null \
    || compgen -G "/etc/pve/nodes/*/lxc/$LXC_CHK.conf" > /dev/null; then
  LXC_NBR=$(pvesh get /cluster/nextid);
  if [ $LXC_CHK -gt 99 ]; then
    echo "ID $LXC_CHK is already in use, using $LXC_NBR instead."
  fi
else
  LXC_NBR=$LXC_CHK;
fi
echo "Will now create LXC Container $LXC_NBR!";

# Options for pct create, as an array so that values with spaces or
# special characters (e.g. the root password) are passed unchanged
pct_opts=( -unprivileged "$LXC_UNPRIVILEGED" -features "nesting=$LXC_NESTING,keyctl=$LXC_KEYCTL" -rootfs "$LXC_ROOTFS_STORAGE:$LXC_ROOTFS_SIZE,acl=1" )
if [ "$LXC_AUTOTAG" -gt 0 ]; then
  lxc_tags="${LXC_TAGS},${SERVICE_TAGS}"
  pct_opts+=( --tags "${lxc_tags%,}" )
fi
if [ "$LXC_THREADS" -gt 0 ]; then
  pct_opts+=( --cores "$LXC_THREADS" )
fi
if [ -n "$LXC_RESSOURCE_POOL" ]; then
  pct_opts+=( --pool "$LXC_RESSOURCE_POOL" )
fi
# Without LXC_PWD the container gets no root password: log in with the SSH key
# from LXC_AUTHORIZED_KEY or with `pct enter` on the Proxmox host (#144)
if [ -n "${LXC_PWD:-}" ]; then
  pct_opts+=( --password "$LXC_PWD" )
else
  echo "LXC_PWD is empty: the container gets no root password, log in with the SSH key or 'pct enter $LXC_NBR'."
fi

# Create the container
pct create "$LXC_NBR" "$LXC_TEMPLATE_STORAGE:vztmpl/$TMPL_NAME" "${pct_opts[@]}"
sleep 2;

if [[ $SERVICE_TAGS == *"docker"* ]]; then
  echo "lxc.apparmor.profile: unconfined" >> /etc/pve/lxc/${LXC_NBR}.conf
fi

# Check vlan configuration
if [[ $LXC_VLAN != "NONE" ]];then VLAN=",tag=$LXC_VLAN"; else VLAN=""; fi
# Reconfigure conatiner
pct set $LXC_NBR -memory $LXC_MEM -swap $LXC_SWAP -hostname $LXC_HOSTNAME -onboot 1 -timezone $LXC_TIMEZONE -features nesting=$LXC_NESTING,keyctl=$LXC_KEYCTL;
if [ $LXC_DHCP == true ]; then
 pct set $LXC_NBR -net0 "name=eth0,bridge=$LXC_BRIDGE,ip=dhcp,type=veth$VLAN"
else
 pct set $LXC_NBR -net0 "name=eth0,bridge=$LXC_BRIDGE,firewall=1,gw=$LXC_GW,ip=$LXC_IP,type=veth$VLAN" -nameserver $LXC_DNS -searchdomain $LXC_DOMAIN
fi

sleep 2

if [ $LXC_MP -gt 0 ]; then
  pct set $LXC_NBR -mp0 $LXC_SHAREFS_STORAGE:$LXC_SHAREFS_SIZE,backup=1,mp=/$LXC_SHAREFS_MOUNTPOINT
  if [[ "$(pvesm status | grep $LXC_SHAREFS_STORAGE | cut -d ' ' -f6)" == "zfspool" ]]; then
    pool=$(grep -A 4 $LXC_SHAREFS_STORAGE /etc/pve/storage.cfg | grep -m1 "pool " | cut -d ' ' -f2)
    dataset=$(grep mp0 /etc/pve/lxc/$LXC_NBR.conf | cut -d ':' -f3 | cut -d',' -f1)
    zfs set recordsize=$LXC_MP_RECORDSIZE $pool/$dataset
  fi
  # A new ext4 volume (e.g. on LVM or directory storage) brings a lost+found
  # owned by the host's root. In an unprivileged container it belongs to
  # "nobody", and services that chown their data directory fail (#117).
  if [ "$LXC_UNPRIVILEGED" -eq 1 ]; then
    pct mount $LXC_NBR > /dev/null
    lost_found=/var/lib/lxc/$LXC_NBR/rootfs/$LXC_SHAREFS_MOUNTPOINT/lost+found
    if [ -d "$lost_found" ]; then
      rmdir "$lost_found" || echo "Could not remove $lost_found"
    fi
    pct unmount $LXC_NBR
  fi
fi

sleep 2;

PS3="Select the Server-Function: "

pct start $LXC_NBR;
sleep 5;
# Set the root ssh key
pct exec $LXC_NBR -- mkdir -p /root/.ssh
pct push $LXC_NBR $LXC_AUTHORIZED_KEY /root/.ssh/authorized_keys
pct push $LXC_NBR "$config" /root/zamba.conf
for f in "$PWD/src/functions.sh" "$PWD/src/constants.conf" "$PWD/src/lxc-base.sh" "$PWD/src/$service/install-service.sh" "$PWD/src/$service/constants-service.conf"; do
  pct push $LXC_NBR $f /root/$(basename $f)
done

if [[ $service == "zmb-ad" ]] || [[ $service == "zmb-ad-join" ]]; then
  pct push $LXC_NBR scripts/create-service-account /usr/bin/create-service-account
  pct push $LXC_NBR scripts/zmb-ad-takeover /usr/local/sbin/zmb-ad-takeover --perms 0750
  pct push $LXC_NBR scripts/zmb-ad-timesync-gpo /usr/local/sbin/zmb-ad-timesync-gpo --perms 0750
fi
if [[ $service == "zmb-ad" ]] || [[ $service == "zmb-ad-join" ]] || [[ $service == "zmb-member" ]] || [[ $service == "zmb-cups" ]]; then
  pct push $LXC_NBR scripts/zmb-root-map /usr/local/sbin/zmb-root-map --perms 0750
fi
if [[ $service == zmb-* ]]; then
  pct push $LXC_NBR scripts/zmb-harden /usr/local/sbin/zmb-harden --perms 0750
fi

pct exec $LXC_NBR -- sed -i "s,\${service},${service}," /root/zamba.conf
pct exec $LXC_NBR -- bash -c "echo LXC_NBR=$LXC_NBR >> /root/zamba.conf"

if [ $debug -gt 0 ]; then dbg=-vx; else dbg=""; fi

echo "Installing basic container setup..."
pct exec $LXC_NBR -- su - root -c "bash $dbg /root/lxc-base.sh"
echo "Install '$service'!"
pct exec $LXC_NBR -- su - root -c "bash $dbg /root/install-service.sh"

pct shutdown $LXC_NBR
if [[ $service == "zmb-ad" ]]; then
  ## set nameserver, ${LXC_IP%/*} extracts the ip address from cidr format
  pct set $LXC_NBR -nameserver ${LXC_IP%/*}
elif [[ $service == "zmb-ad-restore" ]]; then
  ## set nameserver, ${LXC_IP%/*} extracts the ip address from cidr format
  pct set $LXC_NBR -nameserver ${LXC_IP%/*}
elif [[ $service == "zmb-ad-join" ]]; then
  pct set $LXC_NBR -nameserver "${LXC_IP%/*} $LXC_DNS"
fi
pct start $LXC_NBR
if [[ $service == "zmb-ad" ]] || [[ $service == "zmb-ad-join" ]]; then
  sleep 5
  # waits until samba answers after the restart
  pct exec $LXC_NBR -- /usr/local/sbin/zmb-root-map --refresh || true
  pct exec $LXC_NBR -- /usr/local/bin/smb-backup 7 || echo "WARNING: the first backup failed, see the messages above."
fi

if [ $preserve_install_scripts -eq 0 ]; then
  for f in constants.conf constants-service.conf functions.sh install-service.sh lxc-base.sh zamba.conf; do
    pct exec $LXC_NBR -- bash -c "if [ -f /root/$f ] ; then rm -f /root/${f} ; fi"
  done
fi