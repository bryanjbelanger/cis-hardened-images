#!/usr/bin/env bash
# Import a built OVA into a throwaway VM, boot it from off 3 times, and require
# the guest SSH banner each time. Needs no login (the password is expired).
# Usage: boot-test.sh <image.ova> <vmware|virtualbox> [work-dir-parent]
set -euo pipefail

OVA="${1:?usage: boot-test.sh <image.ova> <vmware|virtualbox> [work-dir-parent]}"
HV="${2:?need vmware or virtualbox}"
[ -f "$OVA" ] || { echo "ERROR: no such file: $OVA" >&2; exit 1; }

FUSION="/Applications/VMware Fusion.app/Contents"
VMRUN="${VMRUN:-$FUSION/Public/vmrun}"
OVFTOOL="${OVFTOOL:-$FUSION/Library/VMware OVF Tool/ovftool}"
LEASES="${LEASES:-/var/db/vmware/vmnet-dhcpd-vmnet8.leases}"
TIMEOUT="${BOOT_TIMEOUT:-300}"
SETTLE="${BOOT_SETTLE:-45}"   # a stop sent sooner after SSH comes up can be ignored

NAME="boottest-$$-$(date +%s)"
WORK=$(mktemp -d "${3:-${TMPDIR:-/tmp}}/boottest.XXXXXX")
VMX="$WORK/$NAME.vmwarevm/$NAME.vmx"
PORT=$((20000 + RANDOM % 20000))

# Last lease wins: dhcpd appends a new block on every renewal.
lease_ip() {
  awk -v mac="$1" '$1=="lease"{ip=$2}
    $1=="hardware" && tolower($3)==tolower(mac) ";"{found=ip}
    END{print found}' "$LEASES"
}

ssh_banner() {  # host port
  [ "$( { exec 3<>"/dev/tcp/$1/$2" && IFS= read -r -t 5 l <&3 && printf '%.4s' "$l"; } 2>/dev/null )" = "SSH-" ]
}

case "$HV" in
  vmware)
    import() {
      mkdir -p "$(dirname "$VMX")"
      # No --lax: it writes hardware version 99, which vmrun refuses to start.
      "$OVFTOOL" --allowExtraConfig --name="$NAME" "$OVA" "$VMX" >/dev/null
    }
    start()   { "$VMRUN" -T fusion start "$VMX" nogui; }
    running() { "$VMRUN" -T fusion list | grep -qF "/$NAME.vmx"; }
    stop()    { "$VMRUN" -T fusion stop "$VMX" soft; }
    up() {
      local mac ip
      mac=$(awk -F'"' '/^ethernet0\.(generatedAddress|address) /{print $2}' "$VMX")
      [ -n "$mac" ] || return 1
      ip=$(lease_ip "$mac")
      [ -n "$ip" ] && ssh_banner "$ip" 22
    }
    destroy() {
      if running; then "$VMRUN" -T fusion stop "$VMX" hard || true; sleep 5; fi
      "$VMRUN" -T fusion deleteVM "$VMX" || echo "WARNING: test VM left at $WORK" >&2
    }
    ;;
  virtualbox)
    import() {
      VBoxManage import "$OVA" --vsys 0 --vmname "$NAME" --basefolder "$WORK" >/dev/null
      VBoxManage modifyvm "$NAME" --nic1 nat --natpf1 "boottest,tcp,127.0.0.1,$PORT,,22"
    }
    # VirtualBox keeps the session lock for a moment after power off.
    retry() { local i; for i in 1 2 3 4 5 6; do "$@" && return 0; sleep 5; done; return 1; }
    start()   { retry VBoxManage startvm "$NAME" --type headless >/dev/null; }
    running() { VBoxManage list runningvms | grep -qF "\"$NAME\""; }
    stop()    { VBoxManage controlvm "$NAME" acpipowerbutton; }
    up()      { ssh_banner 127.0.0.1 "$PORT"; }
    destroy() {
      if running; then VBoxManage controlvm "$NAME" poweroff || true; sleep 5; fi
      retry VBoxManage unregistervm "$NAME" --delete >/dev/null 2>&1 || echo "WARNING: test VM left at $WORK" >&2
    }
    ;;
  *) echo "ERROR: hypervisor must be vmware or virtualbox" >&2; exit 1 ;;
esac

created=0
cleanup() { [ "$created" = 0 ] || destroy; rmdir "$WORK"/* "$WORK" 2>/dev/null || true; }
trap cleanup EXIT

wait_until() {  # command...
  local end=$((SECONDS + TIMEOUT))
  until "$@"; do [ $SECONDS -lt $end ] || return 1; sleep 5; done
}
stopped() { ! running; }

echo "==> importing $(basename "$OVA") as $NAME"
created=1
import
for boot in 1 2 3; do
  start
  wait_until up || { echo "FAIL: boot $boot did not reach SSH in ${TIMEOUT}s" >&2; exit 1; }
  echo "boot $boot: SSH is up"
  sleep "$SETTLE"
  stop
  wait_until stopped || { echo "FAIL: guest did not shut down after boot $boot" >&2; exit 1; }
done
echo "PASS: $(basename "$OVA") booted from off 3 times"
