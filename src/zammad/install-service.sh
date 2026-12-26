#!/bin/bash

# Authors:
# (C) 2021 Idea an concept by Christian Zengel <christian@sysops.de>
# (C) 2021 Script design and prototype by Markus Helmke <m.helmke@nettwarker.de>
# (C) 2021 Script rework and documentation by Thorsten Spille <thorsten@spille-edv.de>

# zammad as podman quadlets with the images of zammad-docker-compose: the apt
# repository of zammad is signed with a SHA1 key, which debian 13 refuses (#156).
# Existing containers with the zammad package: scripts/zammad-migrate.

set -euo pipefail

source /root/functions.sh
source /root/zamba.conf
source /root/constants-service.conf

inst_zammad_quadlets

echo "waiting for zammad (the first start pulls the images and builds the database)"
code=000
for _ in $(seq 1 180); do
  code=$(curl -sk -o /dev/null -w '%{http_code}' https://127.0.0.1/ || true)
  [ "$code" = 200 ] && break
  sleep 5
done
[ "$code" = 200 ] || { echo "zammad does not answer (last answer $code): systemctl status 'zammad-*'" >&2; exit 1; }

# the demo customer of the seeds
podman exec zammad-railsserver bundle exec rails r "User.find_by(email: 'nicole.braun@zammad.org')&.destroy" < /dev/null || true

echo -e "\nzammad runs as podman quadlets (systemctl status 'zammad-*')."
echo -e "Continue with the setup in your browser: https://${LXC_HOSTNAME}.${LXC_DOMAIN}/ (https://$(lxc_ipv4)/)"
echo -e "Settings: /etc/zammad/zammad.env, daily backups in the podman volume zammad-backup.\n"
