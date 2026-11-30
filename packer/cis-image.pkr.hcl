# CIS-hardened image build, one template for both hypervisors.
#
# Render the provisioning files first — Packer consumes what render.sh produces:
#   DRIVER=packer ./render.sh <target>          # kickstart with `reboot --eject`
#   packer build -var-file=packer/vars/<target>.pkrvars.hcl packer/
#
# Notes that cost real debugging to learn:
#   * cd_label = OEMDRV is the whole delivery mechanism for EL. Anaconda
#     auto-loads a kickstart from a volume with that label, so NO boot_command
#     and none of its timing fragility. Packer builds that ISO from cd_files.
#   * The kickstart must `reboot --eject`, not `poweroff`: Packer waits for SSH
#     on the INSTALLED system. --eject drops the media so EFI does not boot the
#     installer a second time.
#   * Run with `-on-error=abort` to keep a failed VM for inspection. Nearly
#     every root cause in this project was found by post-mortem on a broken
#     build; the default cleanup would have destroyed the evidence.

variable "target" {
  type = string
}
variable "iso_url" {
  type = string
}
variable "iso_checksum" {
  type = string
}
variable "vm_name" {
  type = string
}
variable "ssg_ds" {
  type = string
}
variable "cis_profile" {
  type = string
}
# Keys typed at the installer boot menu. Empty for every build except EL10 FIPS.
variable "boot_command" {
  type    = list(string)
  default = []
}
variable "guest_os_type_vmware" {
  type    = string
  default = "centos9-64"
}
variable "guest_os_type_virtualbox" {
  type    = string
  default = "RedHat9_64"
}
variable "ssh_username" {
  type    = string
  default = "builder"
}
variable "ssh_password" {
  type      = string
  sensitive = true
}
variable "root_password" {
  type      = string
  sensitive = true
}
variable "disk_size_mb" {
  type    = number
  default = 40960
}
variable "memory_mb" {
  type    = number
  default = 4096
}
variable "cpus" {
  type    = number
  default = 2
}
variable "cd_label" {
  type    = string
  default = "OEMDRV"
  # OEMDRV for EL (Anaconda auto-loads a kickstart from it); CIDATA for Ubuntu
  # (Subiquity's NoCloud datasource).
}
variable "provisioning_dir" {
  type    = string
  default = "ks"
  # "ks" holds ks.cfg; "cidata" holds user-data + meta-data.
}
variable "staged_datastream" {
  type    = string
  default = ""
  # Optional local path to a SCAP datastream uploaded before remediation, for
  # targets whose distro packages lack one (Ubuntu).
}
variable "render_suffix" {
  type    = string
  default = ""
}

variable "profile_kind" {
  type    = string
  default = "cis"
  # cis | stig. site-policy.sh needs this: the two benchmarks disagree about
  # rsyslog, so the policy must follow the benchmark rather than hardcode one.
}

variable "variant" {
  type    = string
  default = "cis"
  # Names the artifact: cis | cis-fips | stig | stig-fips. This MUST be in the
  # asset name. Without it a FIPS build and its non-FIPS sibling produce the
  # identical file name, and `gh release upload --clobber` silently publishes
  # whichever finished last under a name that claims to be the other.
}
variable "site_role" {
  type    = string
  default = "base"
  # base | docker. docker turns the ISO build into the local twin of the
  # docker-do image: site-policy.sh opens 443 and the bridge forwards, and
  # docker-policy.sh installs the daemon. Set by build-packer.sh's role argument.
}
variable "output_dir" {
  type    = string
  default = "build/packer"
}

# --- DigitalOcean Docker host -------------------------------------------------
# Used ONLY by the docker-do build below. The digitalocean builder is a snapshot
# builder: it boots a published cloud image, provisions it and images the result.
# It never sees installation media, which is why iso_url/iso_checksum are inert
# on that path and why the 21 mount/partition rules cannot be satisfied there.
#
# There is NO do_api_token variable, on purpose. The plugin reads
# DIGITALOCEAN_TOKEN (or DIGITALOCEAN_ACCESS_TOKEN / DIGITALOCEAN_API_TOKEN)
# from the environment. Declaring a variable for it invites someone to put a
# credential in a .pkrvars.hcl file, and this repository holds no secrets.
variable "do_image" {
  type    = string
  default = "ubuntu-24-04-x64"
}
variable "do_region" {
  type    = string
  default = "nyc3"
}
variable "do_size" {
  type    = string
  default = "s-2vcpu-4gb"
}
variable "do_snapshot_name" {
  type    = string
  default = ""
}
variable "do_tags" {
  type    = list(string)
  default = ["cis-hardened", "packer-build"]
}

locals {
  # Artifact naming contract with consumers (the desktop-hypervisor-mcp image
  # catalog resolves assets by EXACT name inside a release chosen by tag):
  #   * NO date/version in the filename — that goes in the release tag, or
  #     "latest" can never be resolved to a predictable asset.
  #   * hypervisor family in the name — the images genuinely differ (guest
  #     agent), so one release carries both and they must not collide.
  #   * arch suffix so adding arm64 later changes nothing else.
  artifact_vmware     = "${var.variant}-${var.target}-vmware-amd64.ova"
  artifact_virtualbox = "${var.variant}-${var.target}-virtualbox-amd64.ova"

  # render.sh writes the kickstart here; Packer turns the directory into the
  # OEMDRV ISO itself, so make_iso is no longer needed for EL targets.
  ks_dir = "build/${var.target}${var.render_suffix}/${var.provisioning_dir}"
}

source "vmware-iso" "cis" {
  vm_name              = var.vm_name
  iso_url              = var.iso_url
  iso_checksum         = var.iso_checksum
  guest_os_type        = var.guest_os_type_vmware
  cpus                 = var.cpus
  memory               = var.memory_mb
  disk_size            = var.disk_size_mb
  disk_adapter_type    = "sata"
  network_adapter_type = "vmxnet3"
  firmware             = "efi"

  cd_files = ["${local.ks_dir}/"]
  cd_label = var.cd_label

  boot_command = var.boot_command

  communicator           = "ssh"
  ssh_username           = var.ssh_username
  ssh_password           = var.ssh_password
  ssh_timeout            = "45m" # install + first boot
  ssh_handshake_attempts = 100   # CIS sshd rate-limits (MaxStartups)

  # No shutdown_command: lock-accounts.sh powers the guest off itself, because
  # by then the build password no longer works for sudo.
  shutdown_timeout = "20m"
  output_directory = "${var.output_dir}/${var.vm_name}-vmware"
  headless         = true
}

source "virtualbox-iso" "cis" {
  vm_name              = var.vm_name
  iso_url              = var.iso_url
  iso_checksum         = var.iso_checksum
  guest_os_type        = var.guest_os_type_virtualbox
  cpus                 = var.cpus
  memory               = var.memory_mb
  disk_size            = var.disk_size_mb
  hard_drive_interface = "sata"
  # VRAM. This is the setting that actually mattered. The plugin creates the VM
  # with 4MB, and the Rocky installer hung dead at the same point in EVERY
  # configuration tried — EFI and BIOS, media on SATA and on IDE, e1000 and
  # virtio — roughly 8s into the kernel, no console output and no disk I/O for
  # ten minutes, never reaching Anaconda.
  #
  # Isolated by building a VM by hand with the same disk, media and NIC but
  # 16MB of VRAM: the installer started immediately, printing "X or window
  # manager startup failed, falling back to text mode". Anaconda attempts a
  # graphical install first, and on a 4MB VMSVGA framebuffer that attempt wedges
  # the guest instead of falling back.
  #
  # Earlier hypotheses, all wrong, recorded so they are not retried: VirtualBox's
  # EFI firmware refusing to boot, the SATA/AHCI media interface, the e1000 NIC,
  # and the ISO's SATA port. Verified directly — EFI with the ISO on port 13 and
  # 32MB VRAM boots the graphical installer, which is the exact configuration
  # upstream PR #192 claims cannot boot. See TROUBLESHOOTING.md.
  gfx_vram_size = 32

  # EFI, matching VMware. BIOS was tried while chasing the install hang and it
  # works for EL — the kickstart's `reqpart --add-boot` lets Anaconda create
  # whatever the platform needs — but it CANNOT work for Ubuntu: autoinstall's
  # curtin storage config hardcodes a 512M ESP mounted at /boot/efi, and on a
  # BIOS guest subiquity refuses with
  #     autoinstall config did not create needed bootloader partition
  # then crashes to a recovery shell. Packer then meets the live installer's
  # sshd, which has no builder account, and reports an authentication error —
  # a misleading symptom for a partitioning failure.
  #
  # EFI is safe here despite the earlier dead end: that was the 4MB VRAM bug,
  # not firmware. Verified directly — EFI with the ISO on SATA port 13 and 32MB
  # VRAM boots the graphical installer, which is also why stock upstream port
  # placement is fine and no patched plugin is needed.
  firmware      = "efi"
  iso_interface = "sata"

  cd_files = ["${local.ks_dir}/"]
  cd_label = var.cd_label

  boot_command = var.boot_command

  # EL VirtualBox images ship WITHOUT Guest Additions, and there is currently no
  # way around it:
  #   * EL has no packaged Guest Additions — EPEL 9 ships nothing named
  #     virtualbox at all. (Requesting one in the kickstart left Anaconda stuck
  #     at an interactive "missing packages ... ignore?" prompt.)
  #   * Oracle's ISO does not compile against RHEL 9.8's kernel:
  #       fileio-r0drv-linux.c: implicit declaration of 'open_with_fake_path'
  #     RHEL reports 5.14 but carries heavy backports, so VirtualBox's
  #     version-gated compatibility code takes the wrong branch. Forcing it past
  #     -Werror does not help; the symbol genuinely is not there.
  #   * Rocky 9 ships no in-tree module either — drivers/virt/ has only coco and
  #     nitro_enclaves.
  # Consequence: `VBoxManage guestcontrol` does not work on EL VirtualBox images.
  # Drive them over SSH, which is what this build does anyway.
  #
  # Ubuntu is NOT affected — it packages virtualbox-guest-utils in universe, so
  # its VirtualBox images get a working agent through the normal kickstart path.
  guest_additions_mode = "disable"

  # EFI + VirtualBox will not boot the installer unless the DVD is explicitly
  # first in the boot order — the VM sat at a black screen for 35 minutes with
  # a 2MB disk, having never reached a bootloader. The hand-driven build set
  # this with `--boot1 dvd` and worked; Packer does not set it for us.
  vboxmanage = [
    ["modifyvm", "{{.Name}}", "--boot1", "dvd"],
    ["modifyvm", "{{.Name}}", "--boot2", "disk"],
    ["modifyvm", "{{.Name}}", "--boot3", "none"],
    ["modifyvm", "{{.Name}}", "--boot4", "none"],
  ]

  communicator           = "ssh"
  ssh_username           = var.ssh_username
  ssh_password           = var.ssh_password
  ssh_timeout            = "45m"
  ssh_handshake_attempts = 100

  shutdown_timeout = "20m"
  output_directory = "${var.output_dir}/${var.vm_name}-virtualbox"
  headless         = true
  format           = "ova"
}

build {
  name    = "cis"
  sources = ["source.vmware-iso.cis", "source.virtualbox-iso.cis"]

  # Ubuntu's packaged SCAP content may not include this release's datastream,
  # so a verified copy rides along and prepare.sh installs it.
  provisioner "file" {
    source      = var.staged_datastream != "" ? var.staged_datastream : "/dev/null"
    destination = "/tmp/${var.ssg_ds}"
  }

  # A FIPS image that is not in FIPS mode must fail the build, not ship.
  provisioner "shell" {
    execute_command = "bash '{{.Path}}'" # /tmp is noexec on these images
    inline = [
      "case '${var.variant}' in *-fips) [ \"$(cat /proc/sys/crypto/fips_enabled)\" = 1 ] || { echo 'ERROR: FIPS variant is not in FIPS mode' >&2; exit 1; } ;; esac",
    ]
  }

  # No-op on EL (toolchain arrives via kickstart); installs it on Ubuntu, where
  # Subiquity cannot.
  provisioner "shell" {
    execute_command = "echo '${var.ssh_password}' | sudo -S bash '{{.Path}}'"
    script          = "prepare.sh"
  }

  # Everything below runs as root inside the installed system. It mirrors the
  # MCP flow exactly, so results stay comparable to the hand-driven baselines.
  provisioner "shell" {
    execute_command = "echo '${var.ssh_password}' | sudo -S bash -eux '{{.Path}}'"
    # A long oscap run can drop the SSH session — observed as a guest kernel
    # soft lockup ("CPU#1 stuck for 31s [oscap]") when the host was
    # oversubscribed by other VMs. Tolerate it: the post-reboot pass below
    # re-runs remediation and completes anything this pass missed.
    expect_disconnect = true
    inline = [
      "oscap xccdf eval --remediate --profile ${var.cis_profile} --report /root/remediation.html /usr/share/xml/scap/ssg/content/${var.ssg_ds} || [ $? -eq 2 ]",
    ]
  }

  # A reboot between remediation passes: several rules (apparmor, kernel args,
  # crypto policy) only take effect on the next boot.
  provisioner "shell" {
    execute_command   = "echo '${var.ssh_password}' | sudo -S bash -eux '{{.Path}}'"
    inline            = ["systemctl reboot"]
    expect_disconnect = true
  }

  # Site policy AFTER the reboot (apparmor enforce needs the new kernel args)
  # and BEFORE the second remediation, so that pass and the final audit both
  # see it. Without this an Ubuntu build scores 357/5 instead of 360/2.
  provisioner "shell" {
    pause_before = "45s"
    # {{.Vars}} is REQUIRED — without it Packer discards environment_vars
    # entirely and site-policy.sh would silently fall back to the CIS branch on
    # a STIG build. This exact omission once shipped provenance reading
    # "unknown" for four fields.
    execute_command  = "echo '${var.ssh_password}' | sudo -S env {{.Vars}} bash '{{.Path}}'"
    script           = "site-policy.sh"
    environment_vars = ["PROFILE_KIND=${var.profile_kind}", "SITE_ROLE=${var.site_role}"]
  }

  # Docker role only, at the same point as in docker-do: before the second
  # remediation pass and its reboot. A base build uploads the script and exits 0.
  provisioner "shell" {
    execute_command  = "echo '${var.ssh_password}' | sudo -S env {{.Vars}} bash -c 'test \"$SITE_ROLE\" = docker || exit 0; exec bash \"$1\"' _ '{{.Path}}'"
    script           = "docker-policy.sh"
    environment_vars = ["SITE_ROLE=${var.site_role}"]
  }

  provisioner "shell" {
    execute_command = "echo '${var.ssh_password}' | sudo -S bash -eux '{{.Path}}'"
    inline = [
      "oscap xccdf eval --remediate --profile ${var.cis_profile} --report /root/remediation2.html /usr/share/xml/scap/ssg/content/${var.ssg_ds} || [ $? -eq 2 ]",
      # The audit immutable flag MUST load last. augenrules concatenates
      # /etc/audit/rules.d in LEXICAL order, and SSG writes the `-e 2` rule to
      # immutable.rules — which sorts 7th of 13 on AlmaLinux 10. Everything
      # after it (logins, modules, perm_mod, privileged, setgid, setuid) is
      # rejected by the kernel because the config is already locked, so the
      # rules sit correctly on disk while `auditctl -l` shows 12 active and 79
      # audit_rules_* checks fail. Measured: 370 pass / 100 fail.
      #
      # Renaming it to sort last is the whole fix. Rocky 10 never hit this only
      # because its content wrote the rules in a different order.
      "if [ -f /etc/audit/rules.d/immutable.rules ]; then mv -f /etc/audit/rules.d/immutable.rules /etc/audit/rules.d/zz-immutable.rules; fi",
      "for f in /etc/audit/rules.d/*.rules; do case \"$(basename \"$f\")\" in zz-*) ;; *) grep -q -- '-e 2' \"$f\" && mv -f \"$f\" \"/etc/audit/rules.d/zz-$(basename \"$f\")\" ;; esac; done",
      # Deliberately NOT `augenrules --load | tail -3` — that pipeline discarded
      # the auditctl rejection message and cost four wrong hypotheses on
      # AlmaLinux 10. dedup-audit-rules.sh loads the rules and keeps the output.
      "true",
    ]
  }

  # SECOND reboot, between remediation and the audit. Not cosmetic: oscap writes
  # audit rules into /etc/audit/rules.d/ but does not load them, and the audit
  # checks the RUNNING configuration. Measured on AlmaLinux 10 STIG — 13 rule
  # files on disk including `-e 2`, yet `auditctl -l` showed only 12 active rules
  # and 79 audit_rules_* checks failed (370 pass / 100 fail). Rocky 10 escaped it
  # only by writing its rules before the first reboot.
  #
  # Rebooting here means the audit measures the system as it will actually boot,
  # which is the state the image ships in — and it applies to every rule whose
  # remediation needs a restart, not just the audit ones.
  provisioner "shell" {
    execute_command   = "echo '${var.ssh_password}' | sudo -S bash -eux '{{.Path}}'"
    inline            = ["systemctl reboot"]
    expect_disconnect = true
  }

  # De-duplicate audit rules before the audit. auditctl aborts the whole load on
  # a duplicate rule ("Rule exists"), so a single repeat between two files in
  # rules.d silently leaves most rules unloaded — 12 of 113 on AlmaLinux 10.
  provisioner "shell" {
    execute_command = "echo '${var.ssh_password}' | sudo -S bash '{{.Path}}'"
    script          = "dedup-audit-rules.sh"
  }

  # journald syslog forwarding off — AFTER the final remediation, which puts it
  # back if this runs earlier (it was in site-policy.sh and did nothing).
  provisioner "shell" {
    execute_command = "echo '${var.ssh_password}' | sudo -S bash '{{.Path}}'"
    script          = "fix-journald-forwarding.sh"
    # Restarting journald can drop the SSH session (seen on VirtualBox). The
    # restart still completes, and the audit after this checks the result.
    expect_disconnect = true
  }

  # Final audit BEFORE sealing — sealing locks root, after which nothing can be
  # inspected. The summary is pulled back to the host as the build's evidence.
  provisioner "shell" {
    # pause_before covers a race the reboot above introduced: Packer reconnects
    # as soon as SSH answers, which can be a sshd that is still going down. The
    # audit then dies with "Script disconnected unexpectedly" ~22 minutes into a
    # build. Seen on VirtualBox first, whose port-forwarded SSH reconnects
    # fastest, but nothing makes VMware immune.
    pause_before    = "45s"
    execute_command = "echo '${var.ssh_password}' | sudo -S bash -eux '{{.Path}}'"
    inline = [
      "oscap xccdf eval --profile ${var.cis_profile} --report /root/cis-report.html --results-arf /root/cis-arf.xml /usr/share/xml/scap/ssg/content/${var.ssg_ds} > /root/audit.txt 2>&1 || true",
      # error= and ERRORS: are NOT decoration. This summary counted only pass and
      # fail, so seven `error` results were invisible in audit.txt across two
      # builds. An `error` means the scanner could not evaluate the rule at all,
      # and `oscap --remediate` only fixes rules that FAIL, so an errored rule is
      # silently never remediated. That is strictly worse than a failure and it
      # must never again be absent from the summary.
      "{ echo pass=$(grep '^Result' /root/audit.txt | grep -c pass); echo fail=$(grep '^Result' /root/audit.txt | grep -c fail); echo error=$(grep '^Result' /root/audit.txt | grep -c error); echo notapplicable=$(grep '^Result' /root/audit.txt | grep -c notapplicable); echo total=$(grep -c '^Rule' /root/audit.txt); echo mount_rules_passing=$(grep -A1 -E 'partition_for|mount_option' /root/audit.txt | grep '^Result' | grep -c pass); echo FAILURES:; grep -B1 '^Result.*fail' /root/audit.txt | grep '^Rule' | sed 's/.*content_rule_//'; echo ERRORS:; grep -B1 '^Result.*error' /root/audit.txt | grep '^Rule' | sed 's/.*content_rule_//'; } > /tmp/audit-summary.txt",
      "cp /root/cis-report.html /tmp/cis-report.html",
      # Guest state behind the rules that are still unexplained. Captured
      # here because sealing locks root and the VM is then destroyed.
      # ssh and firewall come FIRST because their absence here is what let two
      # unreachable images ship. Note this runs BEFORE seal.sh, so the host keys
      # listed are the build's own keys, which seal.sh then deletes and rearms
      # via cis-ssh-keygen.service. The arming itself is verified inside seal.sh,
      # which exits non-zero and fails the build if it cannot confirm it.
      "{ echo '## ssh (pre-seal)'; echo \"ssh_enabled=$(systemctl is-enabled ssh 2>&1)\"; echo \"ssh_socket_enabled=$(systemctl is-enabled ssh.socket 2>&1)\"; echo \"ssh_active=$(systemctl is-active ssh 2>&1)\"; ls -l /etc/ssh/ssh_host_* 2>&1 | head -12; sshd -t 2>&1 | head -5; echo '## listening sockets'; ss -lntp 2>/dev/null | head -12; echo; echo '## firewall'; echo \"nftables_enabled=$(systemctl is-enabled nftables 2>&1)\"; echo \"nftables_active=$(systemctl is-active nftables 2>&1)\"; echo \"ruleset_lines=$(nft list ruleset 2>/dev/null | wc -l)\"; nft list ruleset 2>&1 | head -60; ls -l /etc/nftables.conf /etc/inet-filter.rules 2>&1; echo; echo '## authselect'; authselect current 2>&1 | head -20; echo; echo '## pam.d/system-auth'; ls -l /etc/pam.d/system-auth; grep -n pam_unix /etc/pam.d/system-auth /etc/pam.d/password-auth 2>&1; echo; echo '## cron'; rpm -q cronie cron 2>&1; systemctl is-enabled crond 2>&1; echo; echo '## aide'; ls -l /var/lib/aide/ 2>&1; echo; echo '## rsyslog'; systemctl is-enabled rsyslog 2>&1; systemctl is-active rsyslog 2>&1; rpm -q rsyslog 2>&1 | head -1; echo; echo '## auditd'; auditctl -s 2>&1 | head -12; echo \"active_rules=$(auditctl -l 2>/dev/null | wc -l)\"; echo \"rulesd=$(ls /etc/audit/rules.d/ 2>/dev/null | tr '\\n' ' ')\"; echo \"immutable_in_files=$(grep -rl -- '-e 2' /etc/audit/rules.d/ 2>/dev/null | tr '\\n' ' ')\"; systemctl is-active auditd 2>&1; echo \"audit-rules_unit=$(systemctl is-enabled audit-rules 2>&1)\"; echo \"auditd_unit=$(systemctl is-enabled auditd 2>&1)\"; augenrules --check 2>&1 | head -3; echo '## audit rule load attempt'; auditctl -R /etc/audit/audit.rules 2>&1 | head -25; echo \"post_load_rules=$(auditctl -l 2>/dev/null | wc -l)\"; } > /tmp/diagnostics.txt 2>&1 || true",
      "chmod a+r /tmp/audit-summary.txt /tmp/cis-report.html /tmp/diagnostics.txt",
    ]
  }

  provisioner "file" {
    direction   = "download"
    source      = "/tmp/audit-summary.txt"
    destination = "${var.output_dir}/${var.vm_name}-${source.type}-audit.txt"
  }

  # The full report, not just the counts. Sealing locks root and the VM is
  # destroyed on success, so a failure that is not explained here can only be
  # explained by rebuilding — which is how a rule failing on one distro but not
  # its sibling stayed unexplained through an entire release cycle.
  provisioner "file" {
    direction   = "download"
    source      = "/tmp/cis-report.html"
    destination = "${var.output_dir}/${var.vm_name}-${source.type}-report.html"
  }

  provisioner "file" {
    direction   = "download"
    source      = "/tmp/diagnostics.txt"
    destination = "${var.output_dir}/${var.vm_name}-${source.type}-diagnostics.txt"
  }

  # Seal, then verify its log, then lock — deliberately three steps. Merging
  # seal and lock once hid a silently-failed AIDE baseline.
  provisioner "shell" {
    # {{.Vars}} is REQUIRED here. Packer substitutes environment_vars only where
    # that placeholder appears; overriding execute_command without it silently
    # drops every variable below, and /etc/cis-image-release shipped with
    # hypervisor/profile/datastream/benchmark all reading "unknown". `sudo -E`
    # does not help — it preserves an environment that was never set. `env`
    # applies them to the script's own process regardless of sudoers SETENV.
    execute_command = "echo '${var.ssh_password}' | sudo -S -E env {{.Vars}} bash -eux '{{.Path}}'"
    script          = "seal.sh"
    # Facts seal.sh cannot discover locally, for /etc/cis-image-release.
    # AUDIT_* are read back out of the audit summary written just above.
    environment_vars = [
      "CIS_PROFILE=${var.cis_profile}",
      "SSG_DS=${var.ssg_ds}",
      "IMAGE_HYPERVISOR=${source.type}",
      "IMAGE_ROLE=${var.site_role}",
    ]
  }

  provisioner "file" {
    direction   = "download"
    source      = "/tmp/cis-image-release"
    destination = "${var.output_dir}/${var.vm_name}-${source.type}-release.txt"
  }

  provisioner "file" {
    direction   = "download"
    source      = "/tmp/seal.log"
    destination = "${var.output_dir}/${var.vm_name}-${source.type}-seal.log"
  }

  # LAST provisioner. It changes builder's password, which breaks any later
  # sudo using the build password — including Packer's own shutdown_command.
  # So it powers the machine off itself, detached, and we expect the disconnect.
  provisioner "shell" {
    execute_command   = "echo '${var.ssh_password}' | sudo -S bash -eux '{{.Path}}'"
    script            = "lock-accounts.sh"
    expect_disconnect = true
  }

  post-processor "shell-local" {
    only = ["virtualbox-iso.cis"]
    inline = [
      "SRC='${var.output_dir}/${var.vm_name}-virtualbox/${var.vm_name}.ova'",
      "OUT='${var.output_dir}/${local.artifact_virtualbox}'",
      "mv -f \"$SRC\" \"$OUT\"",
      "(cd \"$(dirname \"$OUT\")\" && shasum -a 256 \"$(basename \"$OUT\")\" > \"$(basename \"$OUT\").sha256\")",
      "ls -lh \"$OUT\" | awk '{print \"OVA: \" $5}'",
    ]
  }

  # vmware-iso produces a vmx+vmdk directory; the shippable artifact is an OVA.
  # ovftool ships with Fusion. (virtualbox-iso already emits format = "ova".)
  post-processor "shell-local" {
    only = ["vmware-iso.cis"]
    inline = [
      "OVFTOOL='/Applications/VMware Fusion.app/Contents/Library/VMware OVF Tool/ovftool'",
      "OUT='${var.output_dir}/${local.artifact_vmware}'",
      "rm -f \"$OUT\"",
      "\"$OVFTOOL\" --lax --allowExtraConfig --compress=9 '${var.output_dir}/${var.vm_name}-vmware/${var.vm_name}.vmx' \"$OUT\"",
      "(cd \"$(dirname \"$OUT\")\" && shasum -a 256 \"$(basename \"$OUT\")\" > \"$(basename \"$OUT\").sha256\")",
      "ls -lh \"$OUT\" | awk '{print \"OVA: \" $5}'",
    ]
  }
}

# =============================================================================
# DigitalOcean Docker host
# =============================================================================
source "digitalocean" "docker" {
  # api_token is deliberately absent — the plugin reads DIGITALOCEAN_TOKEN from
  # the environment. See the variable comments above.
  image  = var.do_image
  region = var.do_region
  size   = var.do_size

  droplet_name  = var.vm_name
  snapshot_name = var.do_snapshot_name != "" ? var.do_snapshot_name : "${var.vm_name}-{{timestamp}}"
  tags          = var.do_tags

  # DO injects the build key into root and creates no other account, so root is
  # the only way in. do-root-access.sh runs first and keeps it that way through
  # remediation — without it the build dies at the first reboot. See F14 in that
  # script's header.
  communicator           = "ssh"
  ssh_username           = "root"
  ssh_timeout            = "20m"
  ssh_handshake_attempts = 100

  monitoring = true
  ipv6       = false
}

# A SEPARATE build block, not another source on the `cis` build. Three of that
# block's steps are actively wrong here:
#   * every provisioner authenticates with `echo password | sudo -S`. There is
#     no builder account and no build password on a Droplet.
#   * lock-accounts.sh sets a published password on builder, runs `passwd -l
#     root` and detaches a poweroff. On this image root IS the administrative
#     account, so that locks the operator out of the host they just paid to
#     build, and the detached poweroff races the builder's own snapshot step.
#   * both shell-local post-processors produce OVAs from a local VM directory
#     that does not exist on this path.
build {
  name    = "docker-do"
  sources = ["source.digitalocean.docker"]

  provisioner "file" {
    source      = var.staged_datastream != "" ? var.staged_datastream : "/dev/null"
    destination = "/tmp/${var.ssg_ds}"
  }

  # FIRST, before anything can disable root login. Everything below depends on
  # this session surviving remediation and two reboots.
  provisioner "shell" {
    execute_command = "bash -eux '{{.Path}}'"
    script          = "do-root-access.sh"
  }

  provisioner "shell" {
    execute_command = "bash '{{.Path}}'"
    script          = "prepare.sh"
  }

  provisioner "shell" {
    execute_command   = "bash -eux '{{.Path}}'"
    expect_disconnect = true
    inline = [
      "oscap xccdf eval --remediate --profile ${var.cis_profile} --report /root/remediation.html /usr/share/xml/scap/ssg/content/${var.ssg_ds} || [ $? -eq 2 ]",
    ]
  }

  # The sshd_disable_root_login fix strips PermitRootLogin from every drop-in.
  # Restore root access before the reboot makes the change effective.
  provisioner "shell" {
    execute_command = "bash -eux '{{.Path}}'"
    script          = "do-root-access.sh"
  }

  provisioner "shell" {
    execute_command   = "bash -eux '{{.Path}}'"
    inline            = ["systemctl reboot"]
    expect_disconnect = true
  }

  # SITE_ROLE=docker is what opens 443 and gives the forward chain its bridge
  # accepts. {{.Vars}} is REQUIRED — see the identical note on the cis build.
  # Dropping it here would silently take the `base` branch and ship a host whose
  # containers cannot talk to anything.
  provisioner "shell" {
    pause_before     = "45s"
    execute_command  = "env {{.Vars}} bash '{{.Path}}'"
    script           = "site-policy.sh"
    environment_vars = ["PROFILE_KIND=${var.profile_kind}", "SITE_ROLE=docker"]
  }

  # Docker goes on BEFORE the second remediation pass and the reboot that
  # follows it, so that pass gets a chance to correct anything the Docker
  # packages install with loose permissions, and so zy-docker.rules is loaded by
  # dedup-audit-rules.sh rather than sitting on disk until first boot.
  provisioner "shell" {
    execute_command = "bash '{{.Path}}'"
    script          = "docker-policy.sh"
  }

  provisioner "shell" {
    execute_command = "bash -eux '{{.Path}}'"
    inline = [
      "oscap xccdf eval --remediate --profile ${var.cis_profile} --report /root/remediation2.html /usr/share/xml/scap/ssg/content/${var.ssg_ds} || [ $? -eq 2 ]",
      "if [ -f /etc/audit/rules.d/immutable.rules ]; then mv -f /etc/audit/rules.d/immutable.rules /etc/audit/rules.d/zz-immutable.rules; fi",
      "for f in /etc/audit/rules.d/*.rules; do case \"$(basename \"$f\")\" in zz-*) ;; *) grep -q -- '-e 2' \"$f\" && mv -f \"$f\" \"/etc/audit/rules.d/zz-$(basename \"$f\")\" ;; esac; done",
      "true",
    ]
  }

  provisioner "shell" {
    execute_command = "bash -eux '{{.Path}}'"
    script          = "do-root-access.sh"
  }

  provisioner "shell" {
    execute_command   = "bash -eux '{{.Path}}'"
    inline            = ["systemctl reboot"]
    expect_disconnect = true
  }

  provisioner "shell" {
    execute_command = "bash '{{.Path}}'"
    script          = "dedup-audit-rules.sh"
  }

  provisioner "shell" {
    execute_command = "bash '{{.Path}}'"
    script          = "fix-journald-forwarding.sh"
    # Restarting journald can drop the SSH session (seen on VirtualBox). The
    # restart still completes, and the audit after this checks the result.
    expect_disconnect = true
  }

  provisioner "shell" {
    pause_before    = "45s"
    execute_command = "bash -eux '{{.Path}}'"
    inline = [
      "oscap xccdf eval --profile ${var.cis_profile} --report /root/cis-report.html --results-arf /root/cis-arf.xml /usr/share/xml/scap/ssg/content/${var.ssg_ds} > /root/audit.txt 2>&1 || true",
      "{ echo pass=$(grep '^Result' /root/audit.txt | grep -c pass); echo fail=$(grep '^Result' /root/audit.txt | grep -c fail); echo error=$(grep '^Result' /root/audit.txt | grep -c error); echo notapplicable=$(grep '^Result' /root/audit.txt | grep -c notapplicable); echo total=$(grep -c '^Rule' /root/audit.txt); echo mount_rules_passing=$(grep -A1 -E 'partition_for|mount_option' /root/audit.txt | grep '^Result' | grep -c pass); echo FAILURES:; grep -B1 '^Result.*fail' /root/audit.txt | grep '^Rule' | sed 's/.*content_rule_//'; echo ERRORS:; grep -B1 '^Result.*error' /root/audit.txt | grep '^Rule' | sed 's/.*content_rule_//'; } > /tmp/audit-summary.txt",
      "cp /root/cis-report.html /tmp/cis-report.html",
      # Same diagnostics as the cis build, plus the docker state. The docker
      # block is the only evidence that the daemon configuration and the
      # first-boot volume unit actually landed, since NONE of it is in the SCAP
      # datastream and the audit above cannot see any of it.
      "{ echo '## ssh (pre-seal)'; echo \"ssh_enabled=$(systemctl is-enabled ssh 2>&1)\"; echo \"ssh_socket_enabled=$(systemctl is-enabled ssh.socket 2>&1)\"; sshd -T 2>&1 | grep -iE 'permitrootlogin|allowgroups|^port '; ls -l /etc/ssh/ssh_host_* 2>&1 | head -12; echo '## listening sockets'; ss -lntp 2>/dev/null | head -12; echo; echo '## firewall'; echo \"nftables_enabled=$(systemctl is-enabled nftables 2>&1)\"; nft list ruleset 2>&1 | head -80; echo; echo '## docker'; docker --version 2>&1; docker compose version 2>&1 | head -1; echo \"docker_enabled=$(systemctl is-enabled docker 2>&1)\"; echo \"docker_active=$(systemctl is-active docker 2>&1)\"; cat /etc/docker/daemon.json 2>&1; echo \"volume_unit=$(systemctl is-enabled cis-docker-data-volume 2>&1)\"; ls -l /usr/local/sbin/cis-docker-data-volume 2>&1; echo; echo '## cloud-init'; cloud-init --version 2>&1; echo \"cloudinit_enabled=$(systemctl is-enabled cloud-init 2>&1)\"; echo; echo '## aide'; ls -l /var/lib/aide/ 2>&1; echo; echo '## auditd'; auditctl -s 2>&1 | head -12; echo \"active_rules=$(auditctl -l 2>/dev/null | wc -l)\"; echo \"docker_rules=$(auditctl -l 2>/dev/null | grep -c docker)\"; echo \"rulesd=$(ls /etc/audit/rules.d/ 2>/dev/null | tr '\\n' ' ')\"; } > /tmp/diagnostics.txt 2>&1 || true",
      "chmod a+r /tmp/audit-summary.txt /tmp/cis-report.html /tmp/diagnostics.txt",
    ]
  }

  provisioner "file" {
    direction   = "download"
    source      = "/tmp/audit-summary.txt"
    destination = "${var.output_dir}/${var.vm_name}-${source.type}-audit.txt"
  }

  provisioner "file" {
    direction   = "download"
    source      = "/tmp/cis-report.html"
    destination = "${var.output_dir}/${var.vm_name}-${source.type}-report.html"
  }

  provisioner "file" {
    direction   = "download"
    source      = "/tmp/diagnostics.txt"
    destination = "${var.output_dir}/${var.vm_name}-${source.type}-diagnostics.txt"
  }

  # Seal LAST. The AIDE baseline it builds must be taken after docker-policy.sh,
  # or the shipped image's first integrity check reports every Docker binary and
  # unit file as an unexpected addition.
  #
  # IMAGE_ROLE=docker tells seal.sh to record the two deliberate deviations this
  # platform forces (key-only root login, no userns-remap) in
  # /etc/cis-image-release, rather than leaving them undocumented.
  provisioner "shell" {
    execute_command = "env {{.Vars}} bash -eux '{{.Path}}'"
    script          = "seal.sh"
    environment_vars = [
      "CIS_PROFILE=${var.cis_profile}",
      "SSG_DS=${var.ssg_ds}",
      "IMAGE_HYPERVISOR=${source.type}",
      "IMAGE_ROLE=docker",
    ]
  }

  provisioner "file" {
    direction   = "download"
    source      = "/tmp/cis-image-release"
    destination = "${var.output_dir}/${var.vm_name}-${source.type}-release.txt"
  }

  provisioner "file" {
    direction   = "download"
    source      = "/tmp/seal.log"
    destination = "${var.output_dir}/${var.vm_name}-${source.type}-seal.log"
  }

  # NO lock-accounts.sh and NO post-processors. See the block comment above.
}
