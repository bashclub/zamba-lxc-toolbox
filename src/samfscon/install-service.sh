#!/bin/bash

# SAMFSCON, the Samba FileServer Console (Dennis Bäumer): shares, share and
# file permissions, sessions and open files of samba file servers in the
# browser, as podman quadlet on its own container: https://HOST (http
# redirects), for the servers in SAMFSCON_SERVERS.
# Domain members: sign-in with a domain account over Kerberos.
# Standalone servers: sign-in with a local account; the password stays in the
# memory of the console for the session (NTLM has no tickets).
# https://github.com/onlinecrash24/SAMFSCON

set -euo pipefail

source /root/functions.sh
source /root/zamba.conf
source /root/constants-service.conf

IFS=',' read -r -a servers <<< "${SAMFSCON_SERVERS:-}"
if [ ${#servers[@]} -eq 0 ]; then
  echo "SAMFSCON_SERVERS is empty: name the samba servers in zamba.conf" >&2
  exit 1
fi
allow_standalone=0
for s in "${servers[@]}"; do
  [[ $s == *:standalone ]] && allow_standalone=1
done

apt update
samfscon_profiles "${servers[@]}"
sam_console_quadlet samfscon "" 443 80 "${LXC_HOSTNAME}.${LXC_DOMAIN}" "Environment=SAMFSCON_SERVERS_FILE=/etc/samfscon/servers.json
Volume=/etc/samfscon/servers.json:/etc/samfscon/servers.json:ro
Environment=SAMFSCON_WORKGROUP=${ZMB_DOMAIN:-WORKGROUP}
Environment=SAMFSCON_ALLOW_STANDALONE=${allow_standalone}
DNSSearch=${ZMB_REALM,,}"

echo -e "\n######################################################################\n\n   SAMFSCON: https://${LXC_HOSTNAME}.${LXC_DOMAIN}\n   servers: ${SAMFSCON_SERVERS}\n   (more servers: /etc/samfscon/servers.json, systemctl restart samfscon)\n\n######################################################################"
