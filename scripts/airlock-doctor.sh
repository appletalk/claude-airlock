#!/usr/bin/env bash
#
# airlock doctor — verify this host can run the sandbox, and that the egress
# firewall actually comes up under the selected engine.
#
# The interesting check is the last one. "The modules are loaded" and "a rootless
# box can raise a default-DROP firewall" are different claims, and only the second
# one matters. So we run a real throwaway container and make it prove containment:
# an allowed host must be reachable and a denied host must not be.
set -uo pipefail

ENGINE="${AIRLOCK_ENGINE:-podman}"
IMAGE="${AIRLOCK_IMAGE:-claude-airlock:base}"
# The two keys that shape the box's network, resolved as bin/claude-airlock does: the
# default, then the host config on top. Read from the config here rather than trusted
# from the caller, because `make doctor` and install.sh pass neither. Only these two:
# the config's AIRLOCK_IMAGE must not replace the base image install.sh asks to check.
PODMAN_NETWORK="${AIRLOCK_PODMAN_NETWORK:-pasta}"
AIRLOCK_DNS="${AIRLOCK_DNS:-}"
# The default egress posture and its proxy socket, only to check a proxy default can launch.
EGRESS_MODE="${AIRLOCK_EGRESS_MODE:-}"
EGRESS_PROXY="${AIRLOCK_EGRESS_PROXY:-}"
# The box runtime, only to prove a gVisor box starts here and is one.
RUNTIME="${AIRLOCK_RUNTIME:-}"
RUNSC="${AIRLOCK_RUNSC:-/usr/local/bin/runsc}"
fail=0
# shellcheck disable=SC1091  # linted on its own (Makefile SHELL_SCRIPTS)
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../lib/host-dns.sh"

ok()   { printf '  \033[32mok\033[0m    %s\n' "$1"; }
bad()  { printf '  \033[31mFAIL\033[0m  %s\n' "$1"; fail=1; }
warn() { printf '  \033[33mwarn\033[0m  %s\n' "$1"; }
hdr()  { printf '\n\033[1m%s\033[0m\n' "$1"; }

# Sourced in a subshell without -u. The launcher sets every AIRLOCK_* default before it
# sources the config, so a config may build on one ("$AIRLOCK_ARTIFACT_DIRS target");
# here almost none are set, and under -u that line would abort the subshell and blank
# both values. AIRLOCK_ENGINE is the one a config is likely to test, so it is set to the
# engine under test. The values are taken only if the config ran to the end (its own EXIT
# trap cleared, so it cannot print after the sentinel), else the defaults stand. No IFS
# trimming: the launcher passes " pasta" as is, and podman refuses it.
CONFIG_FILE="${AIRLOCK_CONFIG:-$HOME/.config/claude-airlock/config}"
if [ -f "$CONFIG_FILE" ]; then
  _cfg="$(
    set +u
    AIRLOCK_PODMAN_NETWORK="$PODMAN_NETWORK" AIRLOCK_ENGINE="$ENGINE"
    AIRLOCK_EGRESS_MODE="$EGRESS_MODE" AIRLOCK_EGRESS_PROXY="$EGRESS_PROXY"
    AIRLOCK_RUNTIME="$RUNTIME" AIRLOCK_RUNSC="$RUNSC"
    # shellcheck disable=SC1090
    { source "$CONFIG_FILE"; } >/dev/null 2>&1
    trap - EXIT
    # (the host directories every box gets, for the gVisor check below. Through `airlock doctor`
    # only the config's extra mounts are seen: the launcher keeps the launching environment's
    # to itself, and adds them at a launch.)
    # (one value a line: a line break inside one would shift every value after it)
    for _v in "$AIRLOCK_PODMAN_NETWORK" "$AIRLOCK_DNS" "$AIRLOCK_EGRESS_MODE" "$AIRLOCK_EGRESS_PROXY" "$AIRLOCK_RUNTIME" "$AIRLOCK_RUNSC" \
              "${AIRLOCK_PASTE_DIR:-}" "${AIRLOCK_EXTRA_MOUNTS:-}"; do
      printf '%s\n' "$(printf '%s' "$_v" | tr '\n' ' ')"
    done
    printf 'end\n'
  )"
  if [ "${_cfg##*$'\n'}" = end ]; then
    { IFS= read -r PODMAN_NETWORK; IFS= read -r AIRLOCK_DNS; IFS= read -r EGRESS_MODE; IFS= read -r EGRESS_PROXY
      IFS= read -r RUNTIME; IFS= read -r RUNSC; IFS= read -r AIRLOCK_PASTE_DIR; IFS= read -r AIRLOCK_EXTRA_MOUNTS; } <<< "$_cfg"
  else
    warn "$CONFIG_FILE did not run to the end; testing the default network and resolvers"
  fi
fi

hdr "engine"
if ! command -v "$ENGINE" >/dev/null 2>&1; then
  bad "$ENGINE not on PATH"
  echo; echo "airlock doctor: cannot continue without a container engine." >&2
  exit 1
fi
ok "$ENGINE found ($("$ENGINE" --version 2>/dev/null | head -1))"

if [ "$ENGINE" = "docker" ]; then
  warn "docker: membership in the 'docker' group is root-equivalent on this host."
  warn "        prefer AIRLOCK_ENGINE=podman (rootless) — see README."
fi

if [ "$ENGINE" = "podman" ]; then
  hdr "rootless prerequisites"
  if [ "$(podman info --format '{{.Host.Security.Rootless}}' 2>/dev/null)" = "true" ]; then
    ok "podman is running rootless (no daemon, no privileged socket)"
  else
    bad "podman is NOT rootless — the main reason to use it is lost"
  fi

  USER="${USER:-$(id -un)}"   # unset under `env -i`, which the test suite uses
  if grep -q "^${USER}:" /etc/subuid 2>/dev/null && grep -q "^${USER}:" /etc/subgid 2>/dev/null; then
    ok "subuid/subgid ranges present for $USER"
  else
    bad "no subuid/subgid range for $USER — rootless containers cannot map users"
    warn "     sudo usermod --add-subuids 100000-165535 --add-subgids 100000-165535 $USER"
  fi

  # The kernel will not autoload netfilter modules for a userns, so anything the
  # firewall needs must already be resident. Builtins are fine and report as such.
  #
  # The v6 modules are as load-bearing as the v4 ones: the firewall programs ip6tables
  # and a `family inet6` ipset, and it ABORTS if the box has a global IPv6 address it
  # cannot filter. A host with no IPv6 stack at all can't need them, so there they are
  # only a warning.
  hdr "netfilter modules (must be resident — a userns cannot autoload them)"
  # Only modules that are ACTUALLY load-bearing are listed. The box's ip6tables is
  # ip6tables-nft, so it never touches the legacy ip6_tables/ip6table_filter; and the nft
  # REJECT target resolves to nft_reject + nf_reject_ipv{4,6}, so the nft_reject_ipv4
  # module can be absent on a host whose firewall demonstrably works. Requiring modules
  # the backend does not use would fail a healthy host and send you fixing the wrong
  # thing — the exact failure mode this script was just rewritten to stop doing.
  resident() { grep -qE "^${1} " /proc/modules 2>/dev/null || [ -d "/sys/module/${1}" ]; }
  missing=()
  for m in nft_compat ip_set ip_set_hash_net xt_set xt_conntrack; do
    if resident "$m"; then ok "$m"; else bad "$m not resident"; missing+=("$m"); fi
  done

  # v6 adds exactly one: the REJECT target for the v6 OUTPUT rule. The firewall aborts
  # rather than run half-contained, so on an IPv6-enabled host a missing one is fatal.
  # A host with no IPv6 stack at all has nothing to contain, so there it is only a note.
  if resident nf_reject_ipv6; then
    ok "nf_reject_ipv6 (IPv6 REJECT target)"
  elif [ -f /proc/net/if_inet6 ]; then
    bad "nf_reject_ipv6 not resident — the box cannot install its IPv6 REJECT rule,"
    bad "     and will REFUSE TO START on this IPv6-enabled host"
    missing+=("nf_reject_ipv6")
  else
    warn "nf_reject_ipv6 not resident (no IPv6 stack on this host — nothing to contain)"
  fi

  if [ ${#missing[@]} -gt 0 ]; then
    warn "     # persist across reboots (needs systemd):"
    warn "     sudo install -m 0644 config/modules-load.d/airlock.conf \\"
    warn "         /etc/modules-load.d/airlock.conf"
    warn "     # and load them now, so you don't have to reboot:"
    warn "     grep -v '^#' config/modules-load.d/airlock.conf | xargs -r sudo modprobe"
    warn "     (on WSL2: set systemd=true under [boot] in /etc/wsl.conf, then wsl --shutdown)"
  fi
fi

# Directories other accounts write (a paste drop box, extra mounts, what lib/relay-copy copies
# from): the checks on them refuse hard-linked files, and a link count can be raced. What holds
# is the kernel's rule that an account links only files it could read and write anyway.
hdr "directories shared between accounts"
if [ "$(cat /proc/sys/fs/protected_hardlinks 2>/dev/null || true)" = 1 ]; then
  ok "fs.protected_hardlinks is 1: nobody can link a file they couldn't read and write into a shared directory"
else
  bad "fs.protected_hardlinks is not 1: an account that writes a shared directory can hard-link another account's file into it (sysctl fs.protected_hardlinks=1)"
fi

hdr "image"
if "$ENGINE" image exists "$IMAGE" 2>/dev/null || "$ENGINE" image inspect "$IMAGE" >/dev/null 2>&1; then
  ok "$IMAGE present"
  # When the base apt layer was last refreshed (bin/install.sh's APT_REFRESH key). The
  # image's own Created time cannot tell you: a cache hit on the apt layer under a fresh
  # Claude Code layer reports today's date for July's packages. Three shapes: a key from
  # bin/install.sh (week, or week.timestamp after `make refresh`); "unkeyed", the
  # Dockerfile default for a build that bypassed install.sh (CI, a bare `podman build`),
  # whose packages are as of that build but on no schedule; and no label at all, an image
  # from before the refresh existed, which may be months stale.
  refresh="$("$ENGINE" image inspect --format '{{index .Config.Labels "org.claude-airlock.apt-refresh"}}' "$IMAGE" 2>/dev/null)"
  case "$refresh" in
    "")      warn "packages: no refresh record (image predates the weekly refresh) — run: make refresh" ;;
    unkeyed) warn "packages: built directly, not via 'make install-airlock' — current as of that build, but not on the weekly refresh" ;;
    *)       ok "packages refreshed: $refresh (weekly on 'make install-airlock'; 'make refresh' forces it)" ;;
  esac
  # A proxy default refuses every launch on an image without the socket bridge.
  case "$EGRESS_MODE" in
    proxy|"proxy "*)
      if [ "$("$ENGINE" image inspect --format '{{index .Config.Labels "org.claude-airlock.egress-proxy"}}' "$IMAGE" 2>/dev/null)" = 1 ]; then
        ok "image supports the proxy egress posture (the default here)"
      else
        bad "the default egress posture is proxy, but $IMAGE predates it — run: make install-airlock"
      fi ;;
  esac
else
  bad "$IMAGE not built — run: make install-airlock"
  echo; exit 1
fi

# The real test: containment must hold in a live box.
#
# init-firewall.sh already self-verifies in BOTH directions and on EVERY address family
# the box can use — a denied host must be unreachable and an allowed host reachable, over
# IPv4 and (where present) IPv6. So we simply run it and report what it says.
#
# We deliberately do NOT swallow its output. An earlier version redirected it to
# /dev/null, caught the non-zero exit, and printed "the firewall could not start" with a
# guess that the netfilter modules were missing — while the modules check directly above
# had just passed, and the true cause was an IPv6 egress leak the firewall had correctly
# detected and reported. A diagnostic that hides the error and then guesses is worse than
# no diagnostic: it sends you off fixing the wrong thing. Show the real message.
#
# The box gets the launcher's network and DNS arguments, not the engine defaults. With a
# loopback-only host resolver, a box without --dns has Google Public DNS appended to its
# resolv.conf, which a real box never sees: the doctor would be testing (and warning
# about) a resolver setup that does not occur. Same helpers, so the same network and
# resolv.conf; the rest of the box (userns, entrypoint) is not the launcher's.
# The launcher refuses a default posture it does not recognise (a typo of proxy must not
# quietly mean a network), so every launch would fail: say so here.
read -ra _ew <<< "$EGRESS_MODE"
case "${_ew[0]:-}" in
  ""|proxy) ;;
  minimal|dev) [ "${#_ew[@]}" = 1 ] || bad "AIRLOCK_EGRESS_MODE='$EGRESS_MODE' is not a posture; every launch is refused" ;;
  *) for _g in "${_ew[@]}"; do
       case "$_g" in github|npm|pypi) ;; *) bad "AIRLOCK_EGRESS_MODE='$EGRESS_MODE' is not minimal, dev, proxy or a group list; every launch is refused"; break ;; esac
     done ;;
esac
case "$EGRESS_MODE" in
  proxy|"proxy "*)
    hdr "egress proxy (the default posture here)"
    _p="${EGRESS_MODE#proxy}"; _p="${_p# }"; _p="${_p:-$EGRESS_PROXY}"
    if [ -z "$_p" ]; then
      bad "AIRLOCK_EGRESS_MODE=proxy names no socket — set AIRLOCK_EGRESS_PROXY"
    elif [ -S "$_p" ]; then
      ok "$_p is a socket (the launch re-checks the full socket rule: airlock egress show)"
    else
      bad "$_p is not a socket — is the proxy running? Every launch is refused until it is"
    fi
    warn "the containment test below checks the firewall postures, not the proxy's allowlist" ;;
esac

# gVisor (AIRLOCK_RUNTIME=runsc): what the launcher requires, then a throwaway box with the
# launcher's runtime flags that has to report gVisor's kernel, not the host's.
case "$RUNTIME" in
  "") ;;
  runsc)
    hdr "gVisor (AIRLOCK_RUNTIME=runsc)"
    _rok=1
    if [ "$ENGINE" != podman ]; then bad "gVisor runs under rootless podman here, not $ENGINE: every launch is refused"; _rok=0; fi
    case "$EGRESS_MODE" in proxy|"proxy "*) ;; *) warn "gVisor needs the proxy posture, and the default here is '${EGRESS_MODE:-minimal}': only projects set to the proxy launch" ;; esac
    # shellcheck disable=SC1091  # linted on its own (Makefile SHELL_SCRIPTS)
    source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../lib/runsc-check.sh"
    if _rc="$(airlock_runsc_check "$RUNSC" 2>&1)"; then
      RUNSC="$_rc"
      ok "$RUNSC$([ -d "${RUNSC%/*}/gvisor-bin" ] && echo ", its helpers") and every directory up to / are root's ($("$RUNSC" --version 2>/dev/null | head -n 1))"
    else
      bad "runsc: $_rc (sudo update-runsc installs it so); every launch is refused"; _rok=0
    fi
    _ps="$(sysctl -n kernel.yama.ptrace_scope 2>/dev/null || cat /proc/sys/kernel/yama/ptrace_scope 2>/dev/null || true)"
    case "${_ps:-0}" in
      0|1) ok "kernel.yama.ptrace_scope is ${_ps:-0} (gVisor with directfs off can trace its own stubs)" ;;
      *) bad "kernel.yama.ptrace_scope is $_ps: gVisor with directfs off needs 1 under rootless podman (docs/gvisor.md)"; _rok=0 ;;
    esac
    # What the host config hands every box from outside the account: under gVisor a box reaches a
    # directory only if the account owns it (owner and group) or everyone may read it; a group or
    # ACL grant doesn't reach it (docs/gvisor.md), and the launcher leaves such a mount out.
    _hd=()
    [ -z "${AIRLOCK_PASTE_DIR:-}" ] || _hd+=( "$AIRLOCK_PASTE_DIR" )
    read -r -d '' -a _hx <<< "${AIRLOCK_EXTRA_MOUNTS:-}" || true
    for _h in "${_hx[@]}"; do _hd+=( "${_h%:*}" ); done
    for _h in "${_hd[@]}"; do
      [ -d "$_h" ] || continue
      if [ "$(stat -c %u:%g "$_h")" = "$(id -u):$(id -g)" ]; then ok "$_h is this account's own: a box under gVisor reaches it"
      elif [ -n "$(find "$_h" -maxdepth 0 -perm -005 2>/dev/null)" ]; then ok "$_h is readable by all: a box under gVisor reaches it (read-only)"
      else bad "$_h is not this account's own (owner and group) and not readable by all: a box under gVisor can't open it, and the launcher leaves it out (keep a copy of your own: docs/gvisor.md)"; fi
    done
    if [ "$_rok" = 1 ]; then
      # Three things the box has to show, each on a line of its own: gVisor's kernel, not the
      # host's; the seccomp profile in force inside gVisor (oci-seccomp: unshare gets the profile's
      # EPERM, not some other failure); a read-only bind that holds (the launcher binds git config
      # and hooks read-only inside the read-write workspace), read first so a missing file can't
      # pass for a refused write.
      _rof="$(mktemp)"; echo doctor > "$_rof"
      trap 'rm -f "$_rof"' EXIT
      # shellcheck disable=SC2016  # the script runs in the box, expanded there
      _k="$("$ENGINE" --runtime "$RUNSC" --runtime-flag ignore-cgroups --runtime-flag network=none \
            --runtime-flag host-uds=open --runtime-flag directfs=false --runtime-flag oci-seccomp \
            run --rm --log-driver none --network none --userns=keep-id:uid=1000,gid=1000 \
            --cap-drop=ALL --security-opt=no-new-privileges \
            --security-opt "seccomp=$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../image/seccomp.json" \
            -v "$_rof:/airlock-doctor-ro:ro" --user 1000:1000 \
            --entrypoint /bin/sh "$IMAGE" -c 'echo "airlock-kernel $(uname -r)"
              if command -v unshare >/dev/null; then echo "airlock-unshare $(unshare -U true 2>&1 && echo allowed)"; else echo "airlock-unshare missing"; fi
              if [ "$(cat /airlock-doctor-ro 2>/dev/null)" != doctor ]; then echo "airlock-ro unreadable"
              elif (echo x > /airlock-doctor-ro) 2>/dev/null; then echo "airlock-ro written"; else echo "airlock-ro held"; fi' 2>&1)"
      _krc=$?
      _kl="$(sed -n 's/^airlock-kernel //p' <<< "$_k")"
      _ul="$(sed -n 's/^airlock-unshare //p' <<< "$_k")"
      _rl="$(sed -n 's/^airlock-ro //p' <<< "$_k")"
      if [ "$_krc" != 0 ] || [ -z "$_kl" ]; then
        bad "a box under gVisor did not start:"; printf '%s\n' "$_k" | tail -n 5 | sed 's/^/        /'
      else
        case "$_kl" in
          *gvisor*) ok "a box under gVisor starts and reports gVisor's kernel ($_kl)" ;;
          *) bad "the box ran, but reported the kernel '$_kl', not gVisor's" ;;
        esac
        case "$_ul" in
          *"Operation not permitted"*) ok "the box's seccomp profile is in force inside gVisor (unshare refused by it)" ;;
          missing) warn "no unshare in $IMAGE: whether the seccomp profile holds inside gVisor wasn't checked" ;;
          *allowed*) bad "unshare worked in the box: the seccomp profile is NOT in force inside gVisor" ;;
          *) bad "unshare failed in the box, but not with the profile's refusal: '$_ul'" ;;
        esac
        case "$_rl" in
          held) ok "a read-only bind holds inside gVisor" ;;
          written) bad "the box wrote to a read-only bind" ;;
          *) bad "the box couldn't read its read-only bind ('${_rl:-no answer}'): the check proves nothing" ;;
        esac
      fi
      [ "$(cat "$_rof")" = doctor ] || bad "the read-only file changed on the host"
      rm -f "$_rof"; trap - EXIT
    fi ;;
  *) bad "AIRLOCK_RUNTIME='$RUNTIME' is not runsc (or empty): every launch is refused" ;;
esac

hdr "live containment test (throwaway box)"
# An account with no network of its own (only its proxy sockets: an agent's own user, say)
# can't resolve or reach anything from a box on the firewall postures. That is the point, not a
# fault: its boxes run on the proxy. What the test blocks still holds.
_nonet=0
case "$EGRESS_MODE" in
  proxy|"proxy "*)
    if command -v ip >/dev/null 2>&1 && [ -z "$(ip route show default 2>/dev/null)$(ip -6 route show default 2>/dev/null)" ]; then
      _nonet=1
    fi ;;
esac
net_args=()
if [ "$ENGINE" = podman ]; then
  case "$PODMAN_NETWORK" in pasta|pasta:*|'') airlock_podman_probe ;; esac
  net_args+=( "$(airlock_podman_network_arg "$PODMAN_NETWORK")" )
  # Not failures: what an older pasta/podman box runs without, and why that is safe.
  case "${PODMAN_NETWORK:-pasta}" in
    pasta|pasta:*)
      airlock_pasta_maps_guest_addr \
        || warn "the pasta podman runs ($_AIRLOCK_PASTA_EXE) predates --map-guest-addr; such a pasta maps no address to the host (measured: Ubuntu 24.04's), so there is none to remove, and the firewall still blocks the host"
      [ -n "${AIRLOCK_DNS:-}" ] || [ -n "$(airlock_podman_pasta_dns_forward)" ] \
        || warn "podman $_AIRLOCK_PODMAN_VER runs no pasta DNS forwarder (that came in 5.0.1): the box uses podman's copy of the host's resolvers" ;;
  esac
fi
while IFS= read -r ns; do
  if [ -n "$ns" ]; then net_args+=( "--dns=$ns" ); fi
done < <(airlock_dns_forwarders "$ENGINE" "$PODMAN_NETWORK")
if fw_out="$("$ENGINE" run --rm --log-driver none \
  "${net_args[@]}" \
  --cap-drop=ALL \
  --cap-add=NET_ADMIN --cap-add=NET_RAW --cap-add=SETUID --cap-add=SETGID \
  --security-opt=no-new-privileges \
  --security-opt "seccomp=$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../image/seccomp.json" \
  -e AIRLOCK_EGRESS_GROUPS="" \
  -e "AIRLOCK_HOST_DNS=$(airlock_host_nameservers)" \
  --entrypoint /bin/bash "$IMAGE" -c '/usr/local/bin/init-firewall.sh' 2>&1)"; then
  # Surface each thing the firewall proved, rather than a bare "passed".
  while IFS= read -r line; do
    case "$line" in
      *"OK: "*)   ok   "${line#*OK: }" ;;
      *"WARN: could not resolve "*|*"WARN: "*" unreachable"*) [ "$_nonet" = 1 ] || warn "${line#*WARN: }" ;;
      *"WARN: "*) warn "${line#*WARN: }" ;;
    esac
  done <<< "$fw_out"
  [ "$_nonet" = 0 ] || ok "this account has no network of its own (no default route) and boxes use the proxy: the firewall postures' reachability checks don't apply here; what they block still holds"
else
  bad "the box FAILED its containment check — it is NOT safe to run the agent in it"
  echo
  printf '%s\n' "$fw_out" | sed 's/^/        /'
  echo
  warn "     read the ERROR line above — that is the real cause."
  warn "     'egress NOT contained' means traffic escaped: the box could reach the"
  warn "     internet despite the firewall. Do not use the sandbox until it is fixed."
fi

hdr ""
if [ "$fail" -eq 0 ]; then
  printf '\033[32mall checks passed\033[0m — %s is ready.\n' "$ENGINE"
else
  printf '\033[31mchecks failed\033[0m — see above.\n'
fi
exit "$fail"
