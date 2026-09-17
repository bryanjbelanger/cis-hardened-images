#!/usr/bin/env bash
# Build the CIS-hardened DigitalOcean Docker host image.
#
# This is deliberately NOT a branch inside build-packer.sh. That script exists
# to manage local hypervisor state — stopping leftover vmware-vmx processes,
# unregistering VirtualBox machines, clearing output directories — and then to
# run render.sh and validate.sh. None of it applies here:
#
#   * render.sh produces a kickstart, an autoinstall user-data or a preseed.
#     The digitalocean builder boots a prepared cloud image, so there is no
#     installer to hand a configuration to and nothing to render.
#   * validate.sh asserts CIS mount options for /home /tmp /var /var/tmp
#     /var/log /var/log/audit in the rendered storage config. There is no
#     storage config on this path and those mounts do not exist as separate
#     filesystems, so the check would fail on a correct build.
#   * there is no local VM to clean up. The artifact is a snapshot in the
#     DigitalOcean account.
#
# COST: this creates a real Droplet and a real snapshot, both billable. Packer
# destroys the Droplet when the build ends. The snapshot persists until deleted.
set -euo pipefail
cd "$(dirname "$0")"

TARGET=ubuntu2404
VARS="packer/vars/do-docker.pkrvars.hcl"

# The plugin accepts DIGITALOCEAN_TOKEN, DIGITALOCEAN_ACCESS_TOKEN or
# DIGITALOCEAN_API_TOKEN. Check for PRESENCE only and never print a value.
# `doctl auth init` stores its own credential in doctl's config, which Packer
# does not read, so being logged into doctl is not sufficient.
if [ -z "${DIGITALOCEAN_TOKEN:-}${DIGITALOCEAN_ACCESS_TOKEN:-}${DIGITALOCEAN_API_TOKEN:-}" ]; then
  echo "ERROR: no DigitalOcean API credential in the environment." >&2
  echo "       export DIGITALOCEAN_TOKEN=... in your shell before running this." >&2
  echo "       doctl's stored credential is NOT used by Packer." >&2
  exit 1
fi

source "targets/${TARGET}.env"

# Ubuntu's packaged SCAP content may not carry this release's datastream, so the
# build stages a verified copy. Fail here, before a Droplet is created and
# billed, rather than twenty minutes into remediation.
DS="build/ssgx/usr/share/xml/scap/ssg/content/${SSG_DS}"
if [ ! -f "$DS" ]; then
  echo "ERROR: staged datastream missing: $DS" >&2
  echo "       The DigitalOcean build needs it for the same reason the Ubuntu" >&2
  echo "       ISO build does. Produce it before building, or this run creates" >&2
  echo "       a billable Droplet and then fails." >&2
  exit 1
fi

SNAPSHOT_NAME="cis-docker-ubuntu2404-$(date -u +%Y%m%d-%H%M%S)"

echo "==> DigitalOcean CIS Docker host build"
echo "    snapshot: $SNAPSHOT_NAME"
echo "    datastream: $DS"
echo "    this creates a billable Droplet and a persistent snapshot"

exec packer build -on-error=abort -only="docker-do.digitalocean.docker" \
  -var "staged_datastream=$(pwd)/$DS" \
  -var "do_snapshot_name=${SNAPSHOT_NAME}" \
  -var-file="$VARS" packer/
