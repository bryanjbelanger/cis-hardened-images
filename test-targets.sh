#!/usr/bin/env bash
# Check every target through target_load (lib/target.sh): ./test-targets.sh
#
# For each target, this asserts that the required values are present and
# valid, that FIPS=yes from the caller beats the target file, and that loading
# all targets in ONE shell (as `render.sh all` does) gives the same values as
# loading each one alone. Only names are printed, never values.
set -euo pipefail
cd "$(dirname "$0")"
source lib/target.sh

CHECKED="PROVISIONER EL_MAJOR SSG_DS CIS_PROFILE SSG_SOURCE STIG_SUPPORTED VMWARE_GUEST_OS VBOX_GUEST_OS FIPS RENDER_DIR STAGED_DS"
snapshot() { local v; for v in $CHECKED; do printf '%s=%s\n' "$v" "${!v:-}"; done; }

fail=0
bad() { echo "✗ $1"; fail=1; }

targets=()
for f in targets/*; do n=${f##*/}; targets+=("${n%.*}"); done

for t in "${targets[@]}"; do
  alone=$(target_load "$t" && snapshot)
  ( target_load "$t"
    case $PROVISIONER in kickstart|autoinstall|preseed) ;; *) exit 1 ;; esac ) || bad "$t: PROVISIONER is not kickstart|autoinstall|preseed"
  ( target_load "$t"; [[ -n $SSG_DS && -n $CIS_PROFILE ]] ) || bad "$t: SSG_DS or CIS_PROFILE is empty"
  ( target_load "$t"; [[ $FIPS == yes || $FIPS == no ]] ) || bad "$t: FIPS is not yes|no"
  ( target_load "$t"; [[ $PROVISIONER != kickstart || -n ${EL_MAJOR:-} ]] ) || bad "$t: kickstart target has no EL_MAJOR"
  ( FIPS=yes; unset _TARGET_FIPS_CLI; target_load "$t"; [[ $FIPS == yes ]] ) || bad "$t: caller FIPS=yes did not win"
  ( target_load "$t"; [[ $(workstation_profile) == *workstation* ]] ) || bad "$t: no workstation profile id"
  printf -v "alone_${t//[^a-zA-Z0-9]/_}" '%s' "$alone"
done

# One shell, all targets in order, with and without a caller FIPS.
for caller_fips in "" yes; do
  ( [[ -n $caller_fips ]] && export FIPS=$caller_fips
    unset _TARGET_FIPS_CLI
    for t in "${targets[@]}"; do
      target_load "$t"
      if [[ -n $caller_fips ]]; then
        [[ $FIPS == yes ]] || { echo "✗ $t: FIPS=yes lost in a multi-target loop"; exit 1; }
      else
        ref="alone_${t//[^a-zA-Z0-9]/_}"
        [[ $(snapshot) == "${!ref}" ]] \
          || { echo "✗ $t: values differ when loaded after other targets: $(diff <(snapshot) <(printf '%s\n' "${!ref}") | grep '^<' | cut -d= -f1 | tr -d '< ' | tr '\n' ' ')"; exit 1; }
      fi
    done ) || fail=1
done

( target_load no-such-target 2>/dev/null ) && bad "unknown target was accepted"

[[ $fail == 0 ]] && echo "✓ ${#targets[@]} targets load correctly"
exit $fail
