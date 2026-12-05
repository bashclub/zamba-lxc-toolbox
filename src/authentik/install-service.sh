#!/bin/bash

# Authors:
# (C) 2021 Idea an concept by Christian Zengel <christian@sysops.de>
# (C) 2021 Script design and prototype by Markus Helmke <m.helmke@nettwarker.de>
# (C) 2021 Script rework and documentation by Thorsten Spille <thorsten@spille-edv.de>

# authentik as podman quadlets (the containers of the docker-compose.yml of
# goauthentik.io): postgresql, server (https on 443, http on 80) and worker.
# The settings are in /etc/authentik, the data in podman volumes on the
# share filesystem (/var/lib/containers). Patch releases come with
# podman-auto-update.timer; for a new release change AUTHENTIK_TAG in
# /etc/containers/systemd/authentik-{server,worker}.container.

set -euo pipefail

source /root/functions.sh
source /root/zamba.conf
source /root/constants-service.conf

inst_authentik_quadlets

echo -e "\n######################################################################\n\n   Enjoy your authentik installation.\n\n######################################################################\n\n    Setup your authentik instance by entering https://$(lxc_ipv4)/if/flow/initial-setup/ into your browser.\n\n######################################################################"
