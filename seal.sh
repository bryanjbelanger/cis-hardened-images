#!/usr/bin/env bash
# Seal a built + audited image for distribution. Runs INSIDE the guest as root
# (copied in and executed via MCP guest ops), immediately before export.
#
# ORDER MATTERS. `passwd -l root` is last because it is one-way: once root is
# locked, MCP guest operations stop working and nothing else can be fixed.
#
# Run this only after the final audit — every change here alters the system,
# and the AIDE baseline must describe the shipped state, not an earlier one.
set -u
# Deliberately NOT `set -e`: several steps here fail by design (dd filling a
# filesystem, shred on absent files) and callers differ — Packer runs scripts
# with `bash -eux`, the MCP path with plain `bash`. Every command that matters
# is checked explicitly instead.
set +e

# The seal log is the artifact the pipeline VERIFIES before locking accounts,
# so it must be retrievable by the unprivileged build user: /root is 0700 and
# Packer's file provisioner downloads as the SSH user, not root. Write it to
# /tmp with world-read, and still echo to stdout for the MCP flow.
SEAL_LOG=${SEAL_LOG:-/tmp/seal.log}
: > "$SEAL_LOG" 2>/dev/null || true
chmod 0644 "$SEAL_LOG" 2>/dev/null || true
log() { echo "[seal] $*" | tee -a "$SEAL_LOG"; }

# ---------------------------------------------------------------- build residue
# These contain the build password in plaintext. They are not secrets by policy
# (public images, root gets locked below), but they are noise no recipient wants.
log "shredding build residue"
for f in /root/anaconda-ks.cfg /root/original-ks.cfg /root/ks-post.log \
         /root/ks-remediation-report.html /root/remediation*.html \
         /root/p[0-9]*.log /root/p[0-9]*.done /root/audit*.txt /root/final*.txt \
         /root/*.txt; do
  [ -f "$f" ] && shred -u "$f" 2>/dev/null || rm -f "$f" 2>/dev/null
done
rm -rf /var/log/installer-failed /var/log/installer-syslog /var/crash/* 2>/dev/null
rm -f /root/.bash_history /home/*/.bash_history 2>/dev/null

# ------------------------------------------------------------------ machine-id
# Every VM cloned from this image would otherwise share one machine ID, which
# collides DHCP DUIDs, journal identity, and anything else keyed on it.
# Truncate (do NOT delete): systemd regenerates on first boot only if the file
# exists and is empty.
log "clearing machine-id"
: > /etc/machine-id
# The dbus compat symlink only applies where /var/lib/dbus exists. It does NOT
# on minimal Rocky 9 (modern dbus reads /etc/machine-id directly), and `ln` into
# a missing directory fails — which aborts the whole seal when the script is run
# under `bash -e`, as Packer does. The MCP path used a looser invocation and
# silently sailed past this.
if [ -d /var/lib/dbus ]; then
  rm -f /var/lib/dbus/machine-id
  ln -sf /etc/machine-id /var/lib/dbus/machine-id
fi

# --------------------------------------------------------------- ssh host keys
# Shipping host keys would make every deployment of this image present the same
# identity — mutually impersonable, and host-key verification becomes worthless.
# Both distro families regenerate missing keys at sshd start / first boot.
log "removing ssh host keys (regenerated on first boot)"
rm -f /etc/ssh/ssh_host_*_key /etc/ssh/ssh_host_*_key.pub 2>/dev/null

# Regeneration is armed with OUR OWN unit, not the distro's.
#
# The previous version ran `systemctl enable ssh-keygen.service 2>/dev/null || true`.
# Ubuntu 24.04's openssh-server ships no such unit — only ssh.service, ssh.socket,
# rescue-ssh.target and sshd-socket-generator — so the enable failed on every build
# and both the redirect and the `|| true` swallowed it. Ubuntu socket-activates
# sshd, so systemd still held port 22 open, spawned sshd on connect, and sshd died
# with no host keys. The shipped image therefore accepted TCP on 22 and closed with
# no banner. Two builds went out that way because nothing verified the result.
#
# ssh-keygen -A creates only the keys that are missing, so this is idempotent and
# safe on EL too. Ordered before BOTH ssh.service and ssh.socket: on Ubuntu the
# socket is what listens, and ordering against the service alone would not help.
log "installing cis-ssh-keygen.service (first-boot host key generation)"
cat > /etc/systemd/system/cis-ssh-keygen.service <<'KEYGEN_UNIT'
[Unit]
Description=Generate missing OpenSSH host keys before sshd accepts connections
Documentation=https://github.com/bryanjbelanger/cis-hardened-images
DefaultDependencies=no
After=local-fs.target
Before=ssh.service ssh.socket sshd.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/bin/ssh-keygen -A

[Install]
WantedBy=multi-user.target
KEYGEN_UNIT
chmod 0644 /etc/systemd/system/cis-ssh-keygen.service

# VERIFY, do not assume. This block is the whole point of the change: a silent
# failure here ships a VM nobody can log into, and the README names SSH as the
# only way in. Fail the build instead.
if ! command -v ssh-keygen >/dev/null 2>&1; then
  log "FATAL: ssh-keygen binary absent — cannot arm host key regeneration"
  exit 1
fi
systemctl daemon-reload
if ! systemctl enable cis-ssh-keygen.service >/dev/null 2>&1; then
  log "FATAL: systemctl enable cis-ssh-keygen.service failed"
  exit 1
fi
if [ ! -L /etc/systemd/system/multi-user.target.wants/cis-ssh-keygen.service ]; then
  log "FATAL: enable reported success but the wants symlink does not exist"
  exit 1
fi
log "ssh host key regeneration armed and verified (cis-ssh-keygen.service)"
systemctl enable sshd-keygen.target >/dev/null 2>&1 || true   # EL, harmless elsewhere

# ------------------------------------------------------------------- log reset
log "truncating logs and login records"
: > /var/log/wtmp 2>/dev/null
: > /var/log/btmp 2>/dev/null
: > /var/log/lastlog 2>/dev/null
find /var/log -type f -name "*.log" -exec truncate -s 0 {} \; 2>/dev/null
journalctl --rotate --vacuum-time=1s >/dev/null 2>&1 || true

# ------------------------------------------------------------- AIDE (CIS 6.1.x)
# Built LAST so the integrity baseline describes the sealed system. Anything
# changed after this point will legitimately show as tampering.
log "initializing AIDE baseline (this takes a few minutes)"
# Deliberately NOT `aideinit`: Ubuntu's wrapper hardcodes a log path under
# /var/log/aide and drops to the _aide user, which forces that directory to be
# _aide-owned — in direct conflict with CIS's root:syslog requirement for
# everything under /var/log. Satisfying one broke the other, repeatedly.
# `aide --init` as root produces the same database in /var/lib/aide and never
# touches /var/log. Verified on Ubuntu 24.04.
if command -v aide >/dev/null 2>&1; then
  # Config path differs by family: EL ships /etc/aide.conf, Debian/Ubuntu ship
  # /etc/aide/aide.conf. Hardcoding the Ubuntu path made aide exit 18
  # ("error in configuration") on Rocky 9 and produce NO baseline — caught only
  # because the seal log is verified before accounts are locked.
  AIDE_CONF=""
  for c in /etc/aide.conf /etc/aide/aide.conf; do
    [ -f "$c" ] && { AIDE_CONF="$c"; break; }
  done
  rc=0
  if [ -n "$AIDE_CONF" ]; then
    log "using aide config $AIDE_CONF"
    aide --config="$AIDE_CONF" --init > /root/aide-init.log 2>&1 || rc=$?
  else
    rc=127; log "WARNING: no aide config found"
  fi
  for db in /var/lib/aide/aide.db.new.gz /var/lib/aide/aide.db.new; do
    [ -s "$db" ] && mv -f "$db" "${db/.new/}"
  done
  log "aide --init exit=$rc"
else
  log "WARNING: aide not installed — no integrity baseline"
fi
AIDE_DB=""
for d in /var/lib/aide/aide.db.gz /var/lib/aide/aide.db; do
  [ -s "$d" ] && { AIDE_DB="$d"; break; }
done
if [ -n "$AIDE_DB" ]; then
  log "AIDE baseline OK: $AIDE_DB ($(ls -l "$AIDE_DB" | awk '{print $5}') bytes)"
else
  log "AIDE BASELINE MISSING — do NOT ship this image (aide exit=$rc)"
fi

# ------------------------------------------------------------ image provenance
# /etc/cis-image-release answers "what am I, and what was I hardened against?"
# from INSIDE a running VM, with no reference to where it was downloaded from.
# Modelled on /etc/os-release. The build passes CIS_PROFILE / SSG_DS / AUDIT_*
# in the environment; everything else is discovered locally.
log "writing /etc/cis-image-release"
# The audit step wrote its summary in the guest; read the counts from there
# rather than threading them through the environment.
_audit_pass="unknown"; _audit_fail="unknown"
if [ -f /tmp/audit-summary.txt ]; then
  _audit_pass=$(grep -oE '^pass=[0-9]+' /tmp/audit-summary.txt | cut -d= -f2)
  _audit_fail=$(grep -oE '^fail=[0-9]+' /tmp/audit-summary.txt | cut -d= -f2)
fi
_ssg_version="unknown"
if command -v rpm >/dev/null 2>&1; then
  _ssg_version=$(rpm -q --qf '%{VERSION}-%{RELEASE}' scap-security-guide 2>/dev/null || echo unknown)
elif command -v dpkg-query >/dev/null 2>&1; then
  _ssg_version=$(dpkg-query -W -f='${Version}' ssg-debderived 2>/dev/null || echo staged)
fi
# The profile's own title carries the benchmark name and version, e.g.
# "CIS Red Hat Enterprise Linux 9 Benchmark for Level 1 - Server".
_benchmark="unknown"
if command -v oscap >/dev/null 2>&1 && [ -n "${SSG_DS:-}" ]; then
  _benchmark=$(oscap info "/usr/share/xml/scap/ssg/content/${SSG_DS}" 2>/dev/null \
    | grep -B1 -F "${CIS_PROFILE:-}" | grep -i "^\s*Title:" | head -1 \
    | sed 's/^[[:space:]]*Title:[[:space:]]*//' || echo unknown)
fi
. /etc/os-release 2>/dev/null || true
cat > /etc/cis-image-release <<PROVENANCE
IMAGE_NAME="CIS-hardened ${PRETTY_NAME:-unknown}"
OS_ID="${ID:-unknown}"
OS_VERSION="${VERSION_ID:-unknown}"
OS_PRETTY_NAME="${PRETTY_NAME:-unknown}"
BUILD_DATE="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
HYPERVISOR="${IMAGE_HYPERVISOR:-unknown}"
FIPS_MODE="$(cat /proc/sys/crypto/fips_enabled 2>/dev/null || echo 0)"
SCAP_PROFILE="${CIS_PROFILE:-unknown}"
SCAP_DATASTREAM="${SSG_DS:-unknown}"
SCAP_CONTENT_VERSION="${_ssg_version}"
BENCHMARK="${_benchmark:-unknown}"
AUDIT_PASS="${_audit_pass:-unknown}"
AUDIT_FAIL="${_audit_fail:-unknown}"
AUDIT_NOTES="Known exceptions are documented at the project README."
IMAGE_ROLE="${IMAGE_ROLE:-base}"
PROJECT_URL="https://github.com/bryanjbelanger/cis-hardened-images"
PROVENANCE
# The Docker host on DigitalOcean deviates from the benchmark in four deliberate
# ways. An audit score shows a failure but not why it was accepted, and the CIS
# Docker Benchmark item is not in the SCAP datastream at all. Recording them in
# the image itself is the only way an operator reading a running host can find
# out.
# Deviations 1 and 3 exist only because of the DigitalOcean builder. The local
# ISO build of the same role has a builder account and the full CIS layout, so
# it records 2 and 4 only. The numbers stay fixed so they mean the same thing on
# both images.
if [ "${IMAGE_ROLE:-base}" = docker ] && [ "${IMAGE_HYPERVISOR:-}" = digitalocean ]; then
  cat >> /etc/cis-image-release <<'DEVIATIONS'
DEVIATION_1="sshd_disable_root_login: root login is permitted with a key (PermitRootLogin prohibit-password). DigitalOcean creates no other account and injects the operator key into root, so disabling it yields an unreachable host. Password authentication remains off."
DEVIATION_3="Filesystem layout: / is a single flat disk. The DigitalOcean builder images a running cloud instance and has no installer, so the separate /tmp /var /var/log /var/log/audit /var/tmp /home volumes the ISO builds create are unavailable. /var/lib/docker alone is recovered as a dedicated LV at first boot (cis-docker-data-volume.service, nodev,nosuid)."
DEVIATIONS
fi
if [ "${IMAGE_ROLE:-base}" = docker ]; then
  cat >> /etc/cis-image-release <<'DEVIATIONS'
DEVIATION_2="CIS Docker 2.8 userns-remap: not enabled. User namespace remapping shifts the ownership of every bind-mounted path, and the OpenEMR stack bind-mounts sites/ and its TLS material."
DEVIATION_4="sysctl_net_ipv4_ip_forward: IPv4 forwarding is enabled. Docker requires it to route container traffic. The nftables forward chain policy is drop and accepts only docker0 and br-* bridge traffic."
DEVIATIONS
fi
chmod 0644 /etc/cis-image-release
# Copy somewhere the unprivileged build user can retrieve it for the manifest.
cp /etc/cis-image-release /tmp/cis-image-release 2>/dev/null || true
chmod 0644 /tmp/cis-image-release 2>/dev/null || true
log "provenance: $(grep -c . /etc/cis-image-release) fields"

# ------------------------------------------------------------- free-space zero
# THE size lever. ovftool compresses the disk, but unallocated blocks still hold
# deleted-file garbage that compresses badly: a measured export was 2.85 GB
# raw and 2.81 GB at --compress=9 — i.e. compression alone bought ~1%, and both
# blew GitHub's 2 GiB release-asset limit. Zeroing free space first lets those
# blocks collapse.
#
# Every mounted filesystem needs it, not just / — the CIS layout puts /home,
# /tmp, /var, /var/tmp, /var/log and /var/log/audit on separate volumes.
log "zeroing free space on each filesystem (slow; this is what makes the OVA shippable)"
for mp in $(findmnt -rno TARGET -t ext4,xfs 2>/dev/null); do
  case "$mp" in
    /proc*|/sys*|/dev*|/run*) continue ;;
  esac
  log "  zeroing $mp"
  # dd MUST fail here with ENOSPC — filling the filesystem is the entire point.
  # Without `|| true` this aborts the seal when run under `bash -e` (Packer).
  dd if=/dev/zero of="${mp}/.zerofill" bs=1M status=none 2>/dev/null || true
  sync
  rm -f "${mp}/.zerofill"
  sync
done
# fstrim helps on thin-provisioned/SSD-backed disks where discard is supported.
fstrim -av >/dev/null 2>&1 || true

# ---------------------------------------------------------------- account state
# NOTE: locking accounts is deliberately NOT done here. Doing it in the same
# script made the seal unverifiable: root ops die instantly, so the log above
# can never be retrieved and a silently-failed AIDE build looks identical to a
# successful one. The pipeline must instead:
#   1. run this script,
#   2. copy /root/seal.log back to the host and CHECK IT (esp. the AIDE line),
#   3. only then run lock-accounts.sh as the final root action.
log "PRE-LOCK SEAL COMPLETE — verify this log, then run lock-accounts.sh"
