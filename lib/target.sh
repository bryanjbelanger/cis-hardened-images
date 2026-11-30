# shellcheck shell=bash disable=SC2034
# Load a build target: `source lib/target.sh; target_load <name>`.
#
# After target_load returns, the caller can read every variable in
# targets/<name>.conf, plus:
#   PROVISIONER     kickstart | autoinstall | preseed (default kickstart)
#   FIPS            yes | no. A FIPS= value in the caller's environment at the
#                   FIRST call wins over the target file (`FIPS=yes ./render.sh x`).
#   SSG_SOURCE, STIG_SUPPORTED, VMWARE_GUEST_OS, VBOX_GUEST_OS  (defaults applied)
#   RENDER_DIR      build/<name><RENDER_SUFFIX>: render.sh writes here, validate.sh reads here
#   STAGED_DS       the staged copy of the target's SCAP datastream
#
# target_load can be called again for another target in the same shell. It
# clears the previous target's variables first, so one target's values do not
# leak into the next (`render.sh all` gave FIPS to only the first EL target).

# Every variable a target file sets or a caller reads from it. TARGET is left
# out because callers set it themselves.
# shortcut: a target variable missing from this list can leak between targets
# in an `all` loop; add new target variables here.
_TARGET_VARS="PROVISIONER EL_MAJOR SSG_DS CIS_PROFILE SSG_SOURCE STIG_SUPPORTED
  VMWARE_GUEST_OS VBOX_GUEST_OS INSTALL_SRC APPSTREAM_URL BASEOS_REPO FIPS"

# CIS Workstation Level 1 id for the loaded target. EL and Ubuntu name it differently.
workstation_profile() {
  local p=${CIS_PROFILE/cis_server_l1/cis_workstation_l1}
  echo "${p/cis_level1_server/cis_level1_workstation}"
}

target_load() {
  local name=$1 envfile="targets/$1.conf"
  [[ -f $envfile ]] || { echo "unknown target: $name (no $envfile)" >&2; return 1; }
  # `=` assigns only when unset, so this keeps the caller's FIPS from the first call.
  : "${_TARGET_FIPS_CLI=${FIPS:-}}"
  # shellcheck disable=SC2086
  unset $_TARGET_VARS
  # shellcheck disable=SC1090
  source "$envfile"
  PROVISIONER=${PROVISIONER:-kickstart}
  FIPS=${_TARGET_FIPS_CLI:-${FIPS:-no}}
  SSG_SOURCE=${SSG_SOURCE:-package}
  STIG_SUPPORTED=${STIG_SUPPORTED:-yes}
  VMWARE_GUEST_OS=${VMWARE_GUEST_OS:-centos9-64}
  VBOX_GUEST_OS=${VBOX_GUEST_OS:-RedHat9_64}
  RENDER_DIR="build/${name}${RENDER_SUFFIX:-}"
  STAGED_DS="build/ssgx/usr/share/xml/scap/ssg/content/${SSG_DS}"
}
