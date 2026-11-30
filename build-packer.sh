#!/usr/bin/env bash
# Wrapper around `packer build` that makes runs repeatable.
#
# Packer leaves a VM behind on failure (we pass -on-error=abort deliberately —
# post-mortems on broken builds have found nearly every root cause in this
# project). But a leftover VM then breaks the NEXT run: deleting its directory
# while vmware-vmx still holds it leaves a zombie process, and the VMware
# plugin's VNC step fails with "connection refused".
#
# So: always stop leftovers BEFORE clearing the output directory.
set -euo pipefail
cd "$(dirname "$0")"
source lib/target.sh

TARGET="${1:?usage: build-packer.sh <target> [fusion|virtualbox] [fips] [cis|stig] [base|docker]}"
HV="${2:-fusion}"
FIPS_MODE="${3:-no}"
# Benchmark to remediate and audit against. CIS is the default; STIG is the DISA
# profile, present in the same datastreams under the plain id
# xccdf_org.ssgproject.content_profile_stig.
PROFILE_KIND="${4:-cis}"
case "$PROFILE_KIND" in
  cis)  ;;
  stig) ;;
  *) echo "profile must be cis|stig" >&2; exit 1 ;;
esac
# VARIANT names the artifact, and must distinguish every combination — a FIPS
# build previously produced the SAME asset name as its non-FIPS sibling.
VARIANT="$PROFILE_KIND"
if [ "$FIPS_MODE" = yes ]; then VARIANT="${VARIANT}-fips"; fi
# Role: docker builds the local twin of the docker-do image. Its disk matches the
# s-2vcpu-4gb Droplet (80 GB). The CIS layout still sizes /var at 4 G, so the
# rest of the disk stays free in vg_sys for growing /var once images arrive.
ROLE="${5:-base}"
ROLE_ARGS=()
case "$ROLE" in
  base)   ;;
  docker) VARIANT="${VARIANT}-docker"; ROLE_ARGS=(-var "site_role=docker" -var "disk_size_mb=81920") ;;
  *) echo "role must be base|docker" >&2; exit 1 ;;
esac
VMRUN="/Applications/VMware Fusion.app/Contents/Public/vmrun"

case "$HV" in
  fusion)     ONLY="cis.vmware-iso.cis";     HYPERVISOR=vmware;     OUT_SUFFIX=vmware ;;
  virtualbox) ONLY="cis.virtualbox-iso.cis"; HYPERVISOR=virtualbox; OUT_SUFFIX=virtualbox ;;
  *) echo "hypervisor must be fusion|virtualbox" >&2; exit 1 ;;
esac

# The output directory is named after vm_name, NOT the target — read it from the
# vars file rather than guessing, or the pre-clean misses and packer aborts with
# "output directory already exists".
VM_NAME=$(grep -E '^\s*vm_name' "packer/vars/${TARGET}.pkrvars.hcl" | cut -d'"' -f2)
# FIPS must be part of the name. The vars file has one vm_name per target, so the
# FIPS and non-FIPS builds of the same target/hypervisor otherwise share a VM
# name, an output directory and a VirtualBox registration. Under max-parallel > 1
# they run at the same time and destroy each other — the non-FIPS rocky9/fusion
# build and its FIPS sibling both failed this way on the first parallel CI run.
# Serial builds never exposed it.
if [ "$PROFILE_KIND" != cis ]; then VM_NAME="${VM_NAME}-${PROFILE_KIND}"; fi
if [ "$FIPS_MODE" = yes ]; then VM_NAME="${VM_NAME}-fips"; fi
if [ "$ROLE" != base ]; then VM_NAME="${VM_NAME}-${ROLE}"; fi
OUT_DIR="build/packer/${VM_NAME}-${OUT_SUFFIX}"

echo "==> stopping any leftover build VMs"
# `grep` exits 1 when nothing matches, which is the NORMAL case here — with
# `set -euo pipefail` that silently killed the whole script. Hence `|| true`.
# Scope to THIS build's VM only. Matching all of build/packer killed a
# concurrently-running build of the other hypervisor — the cleanup must never
# touch a sibling build.
# `||` binds LOOSER than `|`, so the previous one-liner
#     list | grep -F "$OUT_DIR/" || true | while read -r vmx; do ... done
# parsed as `(list | grep) || (true | while read ...)`. Grep MATCHING a leftover
# VM returns 0, so the while loop never ran; grep NOT matching ran the loop
# against the empty output of `true`. The stop loop was unreachable either way,
# and `rm -rf "$OUT_DIR"` below then deleted files a live vmware-vmx still held —
# exactly the zombie this step exists to prevent. Capture first, then iterate.
RUNNING="$("$VMRUN" -T fusion list 2>/dev/null | grep -F "$(pwd)/$OUT_DIR/" || true)"
while IFS= read -r vmx; do
  [ -n "${vmx:-}" ] || continue
  echo "    stopping $(basename "$vmx")"; "$VMRUN" -T fusion stop "$vmx" hard >/dev/null 2>&1 || true
done <<< "$RUNNING"
# VirtualBox registers machines by name GLOBALLY, so a leftover registration —
# even powered off — makes the next build fail with "Machine settings file
# already exists". Stopping is not enough; it must be unregistered and deleted.
if [ "$HV" = virtualbox ]; then
  if VBoxManage showvminfo "$VM_NAME" >/dev/null 2>&1; then
    echo "    removing existing vbox VM $VM_NAME"
    VBoxManage controlvm "$VM_NAME" poweroff >/dev/null 2>&1 || true
    sleep 2
    VBoxManage unregistervm "$VM_NAME" --delete >/dev/null 2>&1 || true
  fi
  rm -rf "$HOME/VirtualBox VMs/$VM_NAME"
fi
# WAIT for vmware-vmx to actually exit before touching the directory. A fixed
# `sleep 3` was not enough: removing the VM's files while the process still held
# them left a zombie vmx, and the next build died with
# "error connecting to VNC: connection refused".
# Match the ABSOLUTE path, not the basename. Every self-hosted runner lives on
# this one Mac, so `vmware-vmx.*cis-rocky9-vmware` also matches a sibling job's
# VM in another workspace and kills a build minutes from finishing.
VMX_PAT="vmware-vmx.*$(pwd)/$OUT_DIR/"
for _ in $(seq 1 30); do
  pgrep -f "$VMX_PAT" >/dev/null 2>&1 || break
  sleep 2
done
if pgrep -f "$VMX_PAT" >/dev/null 2>&1; then
  echo "    vmx still alive after 60s — force killing"
  pkill -f "$VMX_PAT" || true
  sleep 5
fi
echo "    clearing $OUT_DIR"
rm -rf "$OUT_DIR"

echo "==> rendering (DRIVER=packer, HYPERVISOR=$HYPERVISOR, FIPS=$FIPS_MODE)"
export RENDER_SUFFIX="-${HV}"
DRIVER=packer HYPERVISOR="$HYPERVISOR" FIPS="$FIPS_MODE" PROFILE="$PROFILE_KIND" ./render.sh "$TARGET"
./validate.sh "$TARGET"

echo "==> packer build"
# Ubuntu (autoinstall) differs from EL only in the delivery volume, the config
# directory, and needing a datastream staged in — see prepare.sh.
target_load "$TARGET"

# FIPS is implemented ONLY for the kickstart family (fips-mode-setup in %post on
# EL9, the installer boot menu on EL10). There is no autoinstall or preseed equivalent here: render.sh's
# fips_arg is assigned once, to "", and never set, so FIPS=yes on Ubuntu or
# Debian silently produced an image named cis-fips-* with no FIPS in it.
# Ubuntu's FIPS modules require an Ubuntu Pro subscription and are not
# something this pipeline can enable; Debian has no equivalent either.
if [ "$FIPS_MODE" = yes ] && [ "$PROVISIONER" != kickstart ]; then
  echo "ERROR: FIPS is not implemented for the ${PROVISIONER} family ($TARGET)." >&2
  echo "       Only EL/kickstart targets can enable FIPS (fips-mode-setup)." >&2
  echo "       Ubuntu FIPS requires an Ubuntu Pro subscription." >&2
  exit 1
fi

# Refuse a STIG build for a target whose datastream has no STIG profile. Without
# this the build installs, reboots, hardens and only then dies in oscap ~20
# minutes in, with an error that does not name the real problem.
if [ "$PROFILE_KIND" = stig ] && [ "$STIG_SUPPORTED" = no ]; then
  echo "ERROR: $TARGET has no STIG profile in ${SSG_DS:-its datastream}." >&2
  echo "       DISA publishes no STIG for this distribution." >&2
  exit 1
fi

EXTRA=()   # NOTE: expanded below as ${EXTRA[@]+"${EXTRA[@]}"} — macOS ships
           # bash 3.2, where "${EXTRA[@]}" on an EMPTY array trips `set -u`.
if [ "$PROVISIONER" = autoinstall ]; then
  EXTRA+=(-var "cd_label=CIDATA" -var "provisioning_dir=cidata")
  [ -f "$STAGED_DS" ] && EXTRA+=(-var "staged_datastream=$(pwd)/$STAGED_DS")
fi
# Without the file, Packer uploads /dev/null as the datastream and remediation
# fails twenty minutes in. Fail here instead.
if [ "$SSG_SOURCE" = staged ] && [ ! -f "$STAGED_DS" ]; then
  echo "ERROR: staged datastream missing: $STAGED_DS (run fetch-ssg.sh)" >&2
  exit 1
fi

# EL10 removed fips-mode-setup: FIPS has to be chosen at install time. The
# installer menu defaults to "Test this media"; one down is "Install ... in FIPS
# mode" (fips=1), and Anaconda carries that into the installed system.
BOOT_ARGS=()
if [ "$FIPS_MODE" = yes ] && [ "${EL_MAJOR:-0}" -ge 10 ]; then
  BOOT_ARGS=(-var 'boot_command=["<down><enter>"]')
fi

PROFILE_ARGS=()
if [ "$PROFILE_KIND" = stig ]; then
  PROFILE_ARGS=(-var "cis_profile=xccdf_org.ssgproject.content_profile_stig")
fi

exec packer build -on-error=abort -only="$ONLY" \
  -var "vm_name=${VM_NAME}" \
  -var "variant=${VARIANT}" \
  -var "profile_kind=${PROFILE_KIND}" \
  ${PROFILE_ARGS[@]+"${PROFILE_ARGS[@]}"} \
  ${BOOT_ARGS[@]+"${BOOT_ARGS[@]}"} \
  ${ROLE_ARGS[@]+"${ROLE_ARGS[@]}"} \
  -var "render_suffix=-${HV}" ${EXTRA[@]+"${EXTRA[@]}"} \
  -var-file="packer/vars/${TARGET}.pkrvars.hcl" packer/
