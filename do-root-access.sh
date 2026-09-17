#!/usr/bin/env bash
# Keep root reachable over SSH on a DigitalOcean build. Runs as root inside the
# droplet BEFORE the first oscap remediation pass.
#
# WHY THIS EXISTS
# On the ISO-installer builds Packer authenticates as `builder`, an unprivileged
# member of the sudo group, so CIS turning off root login costs nothing. A
# DigitalOcean droplet has no such account: DO injects the build key into root
# and root is the only way in. Two separate rules would therefore end the build:
#
#   1. sshd_disable_root_login sets `PermitRootLogin no` during remediation
#      pass 1. The reboot that follows is the last time Packer ever connects.
#   2. site-policy.sh writes `AllowGroups sudo`. root's primary group is root,
#      not sudo, so even with PermitRootLogin allowed sshd would refuse it.
#
# WHY A 00-00- DROP-IN, RE-APPLIED AFTER EVERY REMEDIATION PASS
# sshd takes the FIRST value it obtains for a keyword and ignores every later
# one. /etc/ssh/sshd_config Includes sshd_config.d/*.conf at the top of the file
# and reads matches in lexical order. The SSG fix for sshd_disable_root_login
# deletes every PermitRootLogin line from sshd_config.d/*.conf, including this
# file's, and writes `PermitRootLogin no` to 00-complianceascode-hardening.conf.
# So the name must sort before that file, and the build must run this script
# again after each oscap pass and before the reboot that follows it.
#
# DEVIATION, DELIBERATE AND RECORDED
# `prohibit-password` is key-only root login, not password root login. This is a
# knowing departure from CIS sshd_disable_root_login and it is the price of the
# platform: a DO image with root login off and no second admin account is an
# image nobody can log into. seal.sh records it in /etc/cis-image-release.
set -uo pipefail

log() { echo "[do-root] $*"; }

install -d -m 0755 /etc/ssh/sshd_config.d

cat > /etc/ssh/sshd_config.d/00-00-do-root-access.conf <<'DROPIN'
# Read before every other drop-in. See do-root-access.sh for why.
PermitRootLogin prohibit-password
DROPIN
# sshd_limit_user_access fails if more than one AllowGroups line exists. Once
# site-policy.sh has written 49-cis-access.conf (which names root), that file
# owns the setting and this one must not add a second line.
if ! grep -qis '^[[:space:]]*AllowGroups[[:space:]]' /etc/ssh/sshd_config.d/49-cis-access.conf; then
  echo 'AllowGroups root sudo' >> /etc/ssh/sshd_config.d/00-00-do-root-access.conf
fi
chmod 0600 /etc/ssh/sshd_config.d/00-00-do-root-access.conf

# Prove sshd actually resolves to what we intended rather than trusting lexical
# order. `sshd -T` prints the effective configuration, which is the only thing
# that matters here.
EFFECTIVE="$(sshd -T 2>/dev/null)"
if [ -z "$EFFECTIVE" ]; then
  log "FATAL: sshd -T produced nothing — cannot verify root access survives"
  exit 1
fi
# sshd -T prints the legacy alias `without-password` for prohibit-password.
case "$EFFECTIVE" in
  *"permitrootlogin prohibit-password"*|*"permitrootlogin without-password"*) log "verified: PermitRootLogin prohibit-password is effective" ;;
  *)
    log "FATAL: effective PermitRootLogin is not prohibit-password:"
    echo "$EFFECTIVE" | grep -i permitrootlogin
    exit 1
    ;;
esac
case "$EFFECTIVE" in
  *allowgroups*root*) log "verified: AllowGroups includes root" ;;
  *)
    log "FATAL: effective AllowGroups does not include root:"
    echo "$EFFECTIVE" | grep -i allowgroups
    exit 1
    ;;
esac

# cloud-init's DigitalOcean datasource must survive into the snapshot, or the
# rebuilt droplet gets no network configuration, no hostname and no injected SSH
# key. Nothing else in this repo touches cloud-init because no other build has
# one, so record what is installed rather than assume.
if command -v cloud-init >/dev/null 2>&1; then
  log "cloud-init present: $(cloud-init --version 2>&1)"
  log "datasource: $(cloud-init query platform 2>/dev/null || echo 'query unavailable')"
else
  log "WARNING: cloud-init absent — a snapshot of this host will not self-configure"
fi

log "root access preserved for the remainder of the build"
exit 0
