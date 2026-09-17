#!/usr/bin/env bash
# CIS Docker Benchmark host controls, run inside the guest as root.
#
# ORDERING: this must run BEFORE seal.sh. seal.sh builds the AIDE integrity
# baseline, and a baseline taken before Docker is installed describes a system
# that no longer exists — every dockerd binary and unit file would report as an
# unexpected addition on the first integrity check of the shipped image.
#
# SCOPE: the CIS Docker Benchmark is a SEPARATE document from the CIS Ubuntu
# Benchmark and its rules are NOT in ssg-ubuntu2404-ds.xml. oscap neither audits
# nor remediates any of this, so there is no score to move and no audit line to
# read. Each control below is applied by hand and verified by hand.
set -uo pipefail
set +e

log() { echo "[docker-policy] $*"; }
fail() { echo "[docker-policy] FATAL: $*"; exit 1; }

# --- install docker-ce from Docker's own repository -------------------------
# Ubuntu's docker.io lags badly. Docker's repo is the supported path and pins
# cleanly. apt is driven non-interactively because there is no terminal here.
export DEBIAN_FRONTEND=noninteractive

install -d -m 0755 /etc/apt/keyrings
if [ ! -s /etc/apt/keyrings/docker.asc ]; then
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc \
    || fail "could not fetch the Docker signing key"
  chmod 0644 /etc/apt/keyrings/docker.asc
fi

ARCH="$(dpkg --print-architecture)"
CODENAME="$(. /etc/os-release && echo "$VERSION_CODENAME")"
printf 'deb [arch=%s signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu %s stable\n' \
  "$ARCH" "$CODENAME" > /etc/apt/sources.list.d/docker.list

apt-get update -y || fail "apt-get update failed after adding the Docker repo"
apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin \
  || fail "docker-ce install failed"

command -v dockerd >/dev/null 2>&1 || fail "dockerd absent after a successful install"
log "installed $(docker --version 2>&1) / $(docker compose version 2>&1 | head -1)"

# --- daemon configuration (CIS Docker section 2) ----------------------------
# userns-remap is DELIBERATELY ABSENT. CIS 2.8 asks for it and it would break
# the workload this image exists to run: remapping shifts every bind-mounted
# path's ownership, and the OpenEMR stack bind-mounts sites/ and its TLS
# material. Turning it on here would produce an image that passes a checklist
# and cannot start the application. Recorded as a deviation rather than hidden.
install -d -m 0755 /etc/docker
cat > /etc/docker/daemon.json <<'DAEMON'
{
  "icc": false,
  "live-restore": true,
  "userland-proxy": false,
  "no-new-privileges": true,
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "10m",
    "max-file": "3"
  },
  "default-ulimits": {
    "nofile": { "Name": "nofile", "Hard": 65535, "Soft": 65535 }
  }
}
DAEMON
chmod 0644 /etc/docker/daemon.json
chown root:root /etc/docker/daemon.json
python3 -c 'import json,sys; json.load(open("/etc/docker/daemon.json"))' \
  || fail "daemon.json is not valid JSON — dockerd would refuse to start"
log "daemon.json written and parsed (icc off, no-new-privileges, live-restore)"

# --- file and socket ownership (CIS Docker section 3) -----------------------
chown root:root /etc/docker
chmod 0755 /etc/docker
for f in /usr/lib/systemd/system/docker.service /usr/lib/systemd/system/docker.socket \
         /lib/systemd/system/docker.service /lib/systemd/system/docker.socket; do
  [ -f "$f" ] || continue
  chown root:root "$f"
  chmod 0644 "$f"
done
log "docker unit files and /etc/docker owned root:root with CIS modes"

# --- auditd coverage (CIS Docker section 1.1) -------------------------------
# Sorted as zz- for exactly the reason cis-image.pkr.hcl documents: augenrules
# concatenates rules.d lexically and the `-e 2` immutable rule has already been
# renamed to sort last. A docker rule file landing after it would be rejected by
# the kernel and silently absent from `auditctl -l`.
cat > /etc/audit/rules.d/zy-docker.rules <<'AUDIT'
-w /usr/bin/dockerd -p wa -k docker
-w /usr/bin/containerd -p wa -k docker
-w /usr/bin/runc -p wa -k docker
-w /var/lib/docker -p wa -k docker
-w /etc/docker -p wa -k docker
-w /etc/docker/daemon.json -p wa -k docker
-w /usr/lib/systemd/system/docker.service -p wa -k docker
-w /usr/lib/systemd/system/docker.socket -p wa -k docker
-w /run/containerd -p wa -k docker
AUDIT
chmod 0640 /etc/audit/rules.d/zy-docker.rules
chown root:root /etc/audit/rules.d/zy-docker.rules
log "docker audit rules staged as zy-docker.rules (loads before zz-immutable)"

# --- /var/lib/docker on its own LV, carved at FIRST BOOT --------------------
# This does NOT happen during the build, and that is not a shortcut.
# A DigitalOcean Droplet snapshot captures the root disk ONLY:
#   "Creating a snapshot of a Droplet does not capture volumes attached to the
#    Droplet. You can create snapshots of volumes separately."
# So a volume attached to the build droplet would cost money, be carved, and
# then be absent from the image. The image therefore ships the LOGIC, and the
# logic runs once on the real droplet after the volume is attached.
cat > /usr/local/sbin/cis-docker-data-volume <<'CARVE'
#!/usr/bin/env bash
# Carve vg_docker on an attached DigitalOcean block volume and mount it at
# /var/lib/docker with nodev,nosuid. Idempotent and refuses to touch a disk that
# already holds data it did not create.
set -uo pipefail
log() { echo "[docker-data] $*"; }

# Already mounted from a previous boot. Nothing to do.
if findmnt -rno TARGET /var/lib/docker >/dev/null 2>&1; then
  log "/var/lib/docker is already a mount point"
  exit 0
fi

# A previous boot carved it but this boot has not mounted it yet.
if [ -e /dev/vg_docker/lv_docker ]; then
  log "vg_docker exists, mounting"
else
  DEV=""
  for cand in /dev/disk/by-id/scsi-0DO_Volume_*; do
    [ -b "$cand" ] || continue
    case "$cand" in *-part*) continue ;; esac
    SIG="$(blkid -p -o value -s USAGE "$cand" 2>/dev/null)"
    if [ -n "$SIG" ]; then
      log "skipping $cand — it already carries a $SIG signature, refusing to destroy data"
      continue
    fi
    DEV="$cand"
    break
  done

  if [ -z "$DEV" ]; then
    log "no empty DigitalOcean block volume found — /var/lib/docker stays on the root disk"
    exit 0
  fi

  log "carving vg_docker on $DEV"
  pvcreate -ff -y "$DEV"            || { log "pvcreate failed"; exit 1; }
  vgcreate vg_docker "$DEV"         || { log "vgcreate failed"; exit 1; }
  lvcreate -l 100%FREE -n lv_docker vg_docker || { log "lvcreate failed"; exit 1; }
  mkfs.ext4 -q -L docker /dev/vg_docker/lv_docker || { log "mkfs failed"; exit 1; }
fi

# Preserve anything docker already wrote to the root disk before taking over the
# path. On a fresh image this is an empty directory and the move is free.
install -d -m 0710 /var/lib/docker
if [ -n "$(ls -A /var/lib/docker 2>/dev/null)" ]; then
  log "existing /var/lib/docker content found, relocating it onto the new volume"
  TMPMNT="$(mktemp -d)"
  mount /dev/vg_docker/lv_docker "$TMPMNT" || { log "temp mount failed"; exit 1; }
  cp -a /var/lib/docker/. "$TMPMNT"/ || { log "content copy failed"; umount "$TMPMNT"; exit 1; }
  umount "$TMPMNT"; rmdir "$TMPMNT"
fi

if ! grep -q '^/dev/vg_docker/lv_docker' /etc/fstab; then
  printf '/dev/vg_docker/lv_docker /var/lib/docker ext4 defaults,nodev,nosuid 0 2\n' >> /etc/fstab
fi
mount /var/lib/docker || { log "mount failed"; exit 1; }

OPTS="$(findmnt -rno OPTIONS /var/lib/docker)"
case "$OPTS" in
  *nodev*) : ;;
  *) log "FATAL: /var/lib/docker mounted without nodev ($OPTS)"; exit 1 ;;
esac
case "$OPTS" in
  *nosuid*) : ;;
  *) log "FATAL: /var/lib/docker mounted without nosuid ($OPTS)"; exit 1 ;;
esac
chmod 0710 /var/lib/docker
log "/var/lib/docker mounted from vg_docker with $OPTS"
exit 0
CARVE
chmod 0700 /usr/local/sbin/cis-docker-data-volume
chown root:root /usr/local/sbin/cis-docker-data-volume

cat > /etc/systemd/system/cis-docker-data-volume.service <<'UNIT'
[Unit]
Description=Carve and mount /var/lib/docker on an attached DigitalOcean block volume
Documentation=https://github.com/bryanjbelanger/cis-hardened-images
After=local-fs.target cloud-init.service
Before=docker.service
RequiresMountsFor=/var/lib

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/cis-docker-data-volume

[Install]
WantedBy=multi-user.target
UNIT
chmod 0644 /etc/systemd/system/cis-docker-data-volume.service

systemctl daemon-reload
systemctl enable cis-docker-data-volume.service >/dev/null 2>&1 \
  || fail "systemctl enable cis-docker-data-volume.service failed"
[ -L /etc/systemd/system/multi-user.target.wants/cis-docker-data-volume.service ] \
  || fail "enable reported success but the wants symlink does not exist"
log "first-boot volume carving armed and verified"

# lvm2 must actually be present in the image or the unit above is decorative.
for b in pvcreate vgcreate lvcreate mkfs.ext4; do
  command -v "$b" >/dev/null 2>&1 || fail "$b absent — the first-boot unit cannot work"
done
log "lvm2 and ext4 tooling present"

# --- leave docker enabled but STOPPED for sealing ---------------------------
# Enabled so the shipped image starts it on boot; stopped now so seal.sh's
# free-space zeroing and AIDE baseline see a quiet filesystem rather than a
# running daemon writing into /var/lib/docker underneath them.
systemctl enable docker.service >/dev/null 2>&1 || fail "could not enable docker.service"
systemctl enable containerd.service >/dev/null 2>&1
systemctl stop docker.socket >/dev/null 2>&1
systemctl stop docker.service >/dev/null 2>&1
log "docker.service enabled for boot and stopped for sealing"

log "docker policy applied"
exit 0
