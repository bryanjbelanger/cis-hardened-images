#!/usr/bin/env bash
# Site policy and residual-rule fixes, run inside the guest as root AFTER the
# first remediation pass and the reboot, so the second pass and the final audit
# both see them.
#
# WHY THIS EXISTS SEPARATELY
# The EL kickstart applies these in %post. Ubuntu cannot: its hardening happens
# post-boot (Subiquity installs `packages:` from the ISO alone), so the
# equivalent work has to live here. Running it on both keeps the two families
# converged — every step is idempotent, so re-applying on EL is harmless.
#
# Each fix here corresponds to a rule that measurably failed without it. They
# are NOT guesses: an Ubuntu 24.04 build scored 357 pass / 5 fail without this
# script and 360 / 2 with the equivalent steps applied by hand.
set -uo pipefail
set +e   # several steps return non-zero harmlessly; Packer runs us with -e

log() { echo "[site-policy] $*"; }

# SITE_ROLE selects what this image is FOR, independently of which benchmark it
# is measured against (PROFILE_KIND).
#   base   - the ISO-installer images. Unchanged behaviour, the default, so an
#            unset variable can never alter an existing build.
#   docker - the DigitalOcean Docker host. Needs root reachable, 443 open and a
#            forward chain that does not silently kill container networking.
SITE_ROLE="${SITE_ROLE:-base}"
log "site role: $SITE_ROLE"

# --- sshd_limit_user_access -------------------------------------------------
# CIS wants sshd to name who may log in. Site policy: the admin group, which
# differs by family (wheel on EL, sudo on Debian/Ubuntu). builder is a member,
# so the shipped image stays reachable.
if getent group sudo >/dev/null 2>&1; then ADMIN_GROUP=sudo; else ADMIN_GROUP=wheel; fi
# On the DigitalOcean image root is the ONLY account — DO injects the operator's
# key into it and there is no builder. `AllowGroups sudo` alone would produce an
# image that boots, answers on 22 and refuses every login, which is the same
# class of defect as the missing host keys in cis-image-ssh-keygen-defect.
# root's primary group is root, so it must be named explicitly.
if [ "$SITE_ROLE" = docker ]; then
  ACCESS_GROUPS="$ADMIN_GROUP root"
else
  ACCESS_GROUPS="$ADMIN_GROUP"
fi
install -d -m 0755 /etc/ssh/sshd_config.d 2>/dev/null
printf 'AllowGroups %s\n' "$ACCESS_GROUPS" > /etc/ssh/sshd_config.d/49-cis-access.conf
chmod 0600 /etc/ssh/sshd_config.d/49-cis-access.conf
# The OVAL check for sshd_limit_user_access requires exactly one AllowGroups
# line across sshd_config*. do-root-access.sh wrote one to keep root reachable
# until this point, so remove it now that 49-cis-access.conf names root.
if [ "$SITE_ROLE" = docker ] && [ -f /etc/ssh/sshd_config.d/00-00-do-root-access.conf ]; then
  sed -i '/^[[:space:]]*AllowGroups[[:space:]]/Id' /etc/ssh/sshd_config.d/00-00-do-root-access.conf
fi
log "sshd restricted to group(s) $ACCESS_GROUPS"

# --- root_path_all_dirs -----------------------------------------------------
# /snap/bin is on root's PATH via /etc/profile.d/apps-bin-path.sh but does not
# exist on a minimal server. Editing /etc/environment or /etc/login.defs does
# NOT fix the rule — the profile.d script re-adds it — so create the directory.
if grep -rqs "/snap/bin" /etc/profile.d/ /etc/environment /etc/login.defs 2>/dev/null; then
  install -d -o root -g root -m 0755 /snap/bin
  log "created /snap/bin (referenced by PATH but absent on minimal installs)"
fi

# --- all_apparmor_profiles_in_enforce_complain_mode -------------------------
# The kernel arguments alone are not enough; profiles must be put into enforce
# mode explicitly. Needs the post-reboot kernel, which is why this runs here.
if command -v aa-enforce >/dev/null 2>&1 && [ -d /etc/apparmor.d ]; then
  aa-enforce /etc/apparmor.d/* >/dev/null 2>&1
  log "apparmor: $(aa-status 2>/dev/null | grep -oE '[0-9]+ profiles are in enforce mode' || echo 'status unavailable')"
fi

# --- file_groupowner_cron_allow ---------------------------------------------
touch /etc/cron.allow && chown root:root /etc/cron.allow && chmod 0640 /etc/cron.allow
log "cron.allow present, root:root 0640"

# --- service masks ----------------------------------------------------------
# journald is the log backend (rsyslog must not run alongside it), this host
# must not accept remote journal entries, and bluetooth has no role on a
# server image. The nftables ruleset is built further down.
# rsyslog: masked, for BOTH benchmarks.
#
# CIS requires journald and rsyslog not to run together
# (ensure_journald_and_rsyslog_not_active_together). STIG has
# service_rsyslog_enabled, so enabling it for STIG builds looked obviously
# right — and MEASURING it showed the opposite:
#
#   rocky10 STIG, rsyslog masked   457 pass / 14 fail, rule PASSES
#   rocky10 STIG, rsyslog enabled  456 pass / 15 fail, rule FAILS
#   rocky9  STIG, rsyslog masked   439 pass / 12 fail
#   rocky9  STIG, rsyslog enabled  438 pass / 13 fail
#
# Enabling rsyslog introduced the very failure it was meant to remove, on both
# targets, with the guest confirmed `enabled` and `active` at audit time. Why
# the rule reports fail in that state is not understood; until it is, the
# measured-better configuration wins over the intuitive one.
for unit in rsyslog.service systemd-journal-remote.socket bluetooth.service; do
  systemctl mask "$unit" >/dev/null 2>&1
done

log "masked rsyslog, journal-remote, bluetooth"

# --- nftables ruleset (CIS 4.3.4 / 4.3.5 / 4.3.6 / 4.3.8) -------------------
# The old code here was `if command -v ufw; then systemctl mask nftables`. It
# never fired: the profile sets var_network_filtering_service=nftables and
# REMOVES ufw during the first remediation pass, so by the time this script runs
# ufw is already gone from PATH. Confirmed in the build log — this script
# printed "masked rsyslog, journal-remote, bluetooth" with no nftables.
#
# Why the ruleset is built by hand. All four nftables rules (set_nftables_table,
# set_nftables_base_chain, set_nftables_loopback_traffic and
# nftables_ensure_default_deny_policy) bind to the Script Check Engine
# (system="http://open-scap.org/page/SCE"). Ubuntu's openscap-scanner is built
# without SCE, so those checks cannot execute and OpenSCAP returns `error`.
# `oscap --remediate` only applies fixes to rules that return FAIL, never ERROR,
# so their fix scripts have never run on any build of this image. The result
# shipped twice: nftables installed and enabled, ruleset EMPTY, and
# nftables_rules_permanent faithfully persisting that emptiness.
#
# These four rules will STILL report `error` after this change. The scanner
# cannot see the outcome either way. This closes the actual gap, not the score,
# and the audit numbers will not move because of it.
#
# SSH is accepted BEFORE the drop policy is set. The SSG guide requires this
# verbatim: "Ensure that a rule allowing ssh has been added to the base chain
# prior to setting the base cahin's policy to drop". Packer is connected over
# this exact link while the script runs, so the ordering below is not optional.
if command -v nft >/dev/null 2>&1; then
  SSH_PORTS="$(sshd -T 2>/dev/null | awk '/^port /{print $2}' | sort -u)"
  [ -n "$SSH_PORTS" ] || SSH_PORTS=22

  nft list table inet filter >/dev/null 2>&1 || nft create table inet filter
  for ch in input forward output; do
    nft list chain inet filter "$ch" >/dev/null 2>&1 \
      || nft create chain inet filter "$ch" "{ type filter hook $ch priority 0 ; policy accept ; }"
  done

  # Start from a known state. Policy is still accept at this point, so the live
  # session is never at risk during the rebuild of the chains.
  for ch in input forward output; do nft flush chain inet filter "$ch"; done

  # Loopback (4.3.6): lo is trusted, and 127/8 or ::1 arriving on any other
  # interface is spoofed.
  nft add rule inet filter input iif lo accept
  nft add rule inet filter input ip saddr 127.0.0.0/8 counter drop
  nft add rule inet filter input ip6 saddr ::1 counter drop
  nft add rule inet filter output oif lo accept

  # Established first, so the in-flight Packer SSH session survives the moment
  # the policy flips to drop.
  nft add rule inet filter input ct state established,related accept
  nft add rule inet filter output ct state established,related accept

  for p in $SSH_PORTS; do
    nft add rule inet filter input tcp dport "$p" ct state new accept
  done

  nft add rule inet filter input ip protocol icmp accept
  nft add rule inet filter input ip6 nexthdr ipv6-icmp accept
  nft add rule inet filter output ct state new accept

  # --- docker host additions ------------------------------------------------
  # Two separate problems, both fatal to the workload and neither visible in the
  # oscap score, because all four nftables rules bind to SCE and report `error`
  # on every build (see the comment above and cis-image-sce-checks-unevaluable).
  #
  # 1. PORT 443. The shipped ruleset opens 22 and nothing else, so Caddy would
  #    be unreachable. Only 443 is added, NOT 80: docker/production/Caddyfile
  #    sets `disable_http_challenge`, so nothing in the stack needs port 80 and
  #    opening it would be gratuitous attack surface.
  #
  # 2. THE FORWARD CHAIN. It ships with `policy drop` and ZERO rules. Docker
  #    writes its own accepts into the `ip filter` table (DOCKER-USER and
  #    friends), but nftables evaluates every base chain registered on a hook
  #    independently and ANY drop verdict is final — so Docker's accepts in
  #    `ip filter` cannot rescue traffic that `inet filter` forward drops. The
  #    result would be containers that start, pass every health check the daemon
  #    performs locally, and cannot reach the network or each other.
  #
  # `"br-*"` is an nftables wildcard matching the bridges docker compose creates
  # per project (br-<network id>), which is where the OpenEMR stack actually
  # lives. docker0 is only the default bridge.
  if [ "$SITE_ROLE" = docker ]; then
    nft add rule inet filter input tcp dport 443 ct state new accept
    nft add rule inet filter forward ct state established,related accept
    nft add rule inet filter forward iifname "docker0" accept
    nft add rule inet filter forward oifname "docker0" accept
    # nft needs the double quotes itself. Without them it parses `*` or `+` as
    # an operator and rejects the rule.
    nft 'add rule inet filter forward iifname "br-*" accept'
    nft 'add rule inet filter forward oifname "br-*" accept'
    log "docker role: 443 open on input, forward accepts for docker0 and br-*"
    # NOTE: oifname accepts are unconditional (not ct state established,related).
    # A published port's inbound SYN arrives on the external interface, gets
    # DNAT'd in prerouting, and is THEN forwarded with iif=<external>,
    # oif=docker0/br-*, ct state=new — established,related only covers the
    # reply half of a connection this host initiated outward, not an inbound
    # connection to a published container port. Restricting to
    # established,related here silently drops every first SYN to a published
    # port while pings, SSH, and outbound container traffic keep working,
    # which is exactly the failure mode this caused on 2026-09-17. Docker's
    # own DOCKER-USER/DOCKER-ISOLATION chains in `ip filter` still gate
    # container-to-container and unpublished-port traffic; this chain only
    # needs to not out-drop what Docker already allows.
  fi

  # VERIFY before dropping. Getting this wrong locks the builder out of its own
  # VM, costs a 22-minute build and ships nothing, so refuse to set policy drop
  # unless the ssh accept rule is provably in the chain.
  #
  # Do NOT write this as `nft list ... | grep -q`. Under `set -o pipefail` (line
  # 15) that expression reports failure NO MATTER WHAT the chain contains:
  #   rule present -> grep -q exits on first match, closing the pipe while nft is
  #                   still writing; nft dies of SIGPIPE (141); pipefail adopts
  #                   141; `!` inverts it to "missing".
  #   rule absent  -> grep exits 1; pipefail adopts 1; `!` inverts it to
  #                   "missing".
  # Both branches abort. Measured on the live build guest 2026-09-16: the rule
  # was present and correct, and the pipeline still returned 141 while the same
  # pipeline with pipefail off returned 0. Capturing into a variable removes the
  # second process, so there is no SIGPIPE and no pipefail interaction.
  CHAIN_INPUT="$(nft list chain inet filter input 2>/dev/null)"
  if [ -z "$CHAIN_INPUT" ]; then
    log "FATAL: cannot read chain inet filter input — refusing to set policy drop"
    exit 1
  fi
  for p in $SSH_PORTS; do
    case "$CHAIN_INPUT" in
      *"dport $p"*) : ;;
      *)
        log "FATAL: ssh accept rule for port $p missing — refusing to set policy drop"
        exit 1
        ;;
    esac
  done
  log "verified: ssh accept rule present for port(s) $(echo $SSH_PORTS | tr '\n' ' ')"

  # Verify the docker additions the same way and for the same reason. A missing
  # forward rule does not lock the builder out, so it would sail through the
  # build and only surface as broken container networking on the live host.
  if [ "$SITE_ROLE" = docker ]; then
    case "$CHAIN_INPUT" in
      *"dport 443"*) log "verified: 443 accept rule present" ;;
      *) log "FATAL: 443 accept rule missing — refusing to set policy drop"; exit 1 ;;
    esac
    CHAIN_FORWARD="$(nft list chain inet filter forward 2>/dev/null)"
    case "$CHAIN_FORWARD" in
      *'"br-*"'*) log "verified: forward chain carries the docker bridge accepts" ;;
      *) log "FATAL: forward chain has no docker bridge accept — refusing to set policy drop"; exit 1 ;;
    esac
  fi

  for ch in input forward output; do nft chain inet filter "$ch" "{ policy drop ; }"; done

  # Persist to the exact path nftables_rules_permanent uses, so if a later
  # remediation pass re-snapshots the live ruleset it is a no-op rather than a
  # conflicting second copy.
  nft list ruleset > /etc/inet-filter.rules
  chmod 0600 /etc/inet-filter.rules
  if [ ! -f /etc/nftables.conf ] || ! grep -q 'inet-filter.rules' /etc/nftables.conf; then
    printf '#!/usr/sbin/nft -f\nflush ruleset\ninclude "/etc/inet-filter.rules"\n' > /etc/nftables.conf
    chmod 0600 /etc/nftables.conf
  fi
  systemctl unmask nftables.service >/dev/null 2>&1
  systemctl enable nftables.service >/dev/null 2>&1
  log "nftables: base chains, loopback, ssh($(echo $SSH_PORTS | tr '\n' ' ')) accept, policy drop, persisted"
else
  log "WARNING: nft absent — no firewall ruleset applied"
fi

# NOTE: /var/log ownership is deliberately NOT touched here. CIS specifies
# PER-FILE group owners (syslog:adm, root:systemd-journal, root:utmp, ...) and a
# blanket `chown -R root:syslog /var/log` broke nine rules when tried. oscap's
# own remediation sets each correctly — let it.

log "site policy applied"
exit 0
