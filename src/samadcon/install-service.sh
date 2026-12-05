#!/bin/bash

# SAMADCON, the Samba AD Console (Dennis Bäumer): users and computers, groups,
# DNS, group policies of an Active Directory (samba or Windows) in the
# browser, as podman quadlet on its own container: https://HOST (http
# redirects). Sign-in with a domain account over Kerberos.
# https://github.com/onlinecrash24/SAMADCON

set -euo pipefail

source /root/functions.sh
source /root/zamba.conf
source /root/constants-service.conf

# the domain controllers; the resolver of this container (LXC_DNS) has to
# serve the zone of the domain, Kerberos finds its KDC through SRV records
dc_hosts=${SAMADCON_DC_HOSTS:-$LXC_DNS}

apt update
sam_console_quadlet samadcon "" 443 80 "${LXC_HOSTNAME}.${LXC_DOMAIN}" "Environment=SAMADCON_REALM=${ZMB_REALM^^}
Environment=SAMADCON_DC_HOSTS=${dc_hosts}
Environment=SAMADCON_ALLOW_CUSTOM_SERVERS=0
DNSSearch=${ZMB_REALM,,}
Volume=samadcon-ca:/etc/samadcon/ca"

echo -e "\n######################################################################\n\n   SAMADCON: https://${LXC_HOSTNAME}.${LXC_DOMAIN}\n   sign in with an account of the domain ${ZMB_REALM^^}\n\n######################################################################"
