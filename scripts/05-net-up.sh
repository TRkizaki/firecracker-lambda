#!/usr/bin/env bash
#
# Create the TAP device and firewall rules for one slot.
#
#   05-net-up.sh <slot>
#
# Needs sudo. Idempotent: safe to run repeatedly for the same slot.
#
# Each slot gets its own /30 and its own TAP. There is deliberately no shared
# bridge, so slots have no route or ARP path to each other — lateral movement
# between functions is structurally impossible rather than policy-dependent.
#
# Specified in docs/04-networking.md.

set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

load_profile

SLOT="${1:-}"
[ -n "$SLOT" ] || die "usage: $(basename "$0") <slot>"
fcl_slot_net "$SLOT"

IFACE="${FCL_DEFAULT_IFACE:-}"

# ------------------------------------------------------------------ sudo ----

if [ "$(id -u)" -eq 0 ]; then
    SUDO=""
elif command -v sudo >/dev/null 2>&1; then
    SUDO="sudo"
    if ! sudo -n true 2>/dev/null; then
        info "creating a TAP device and firewall rules needs root"
        sudo -v || die "could not obtain sudo — run 'sudo -v' first, then retry"
    fi
else
    die "this script needs root and sudo is not available"
fi

# ------------------------------------------------------- collision check ----

# Guards against the failure where bringing up a slot silently steals a route
# from a VPN, a container bridge, or a cloud VPC. The symptom reads as "the VM
# has no network"; the actual damage is that the *host* lost a route, which can
# drop the session you are working over.
#
# Preflight picks a non-colliding base, but a VPN connected since then would not
# have been seen, so this is re-checked at the moment of use.
while read -r net; do
    [ -n "$net" ] || continue
    # A route via our own TAP is expected on a re-run, not a collision.
    case "$net" in "${FCL_HOST_IP}/"*|"${FCL_SUBNET}") continue ;; esac
    if cidr_overlaps "$FCL_SUBNET" "$net"; then
        err "guest subnet ${FCL_SUBNET} overlaps an existing route: ${net}"
        err "bringing this slot up would take that route away from the host."
        err "re-run 'make preflight' to choose a different base range."
        exit 1
    fi
done < <(host_networks)

# --------------------------------------------------------------- tap dev ----

if ip link show "$FCL_TAP" >/dev/null 2>&1; then
    info "${FCL_TAP} already exists"
else
    # `user` makes the device openable by an unprivileged process, which is what
    # lets Firecracker itself run without root.
    $SUDO ip tuntap add "$FCL_TAP" mode tap user "$(id -un)" \
        || die "failed to create ${FCL_TAP}"
    info "created ${FCL_TAP} (owner: $(id -un))"
fi

if ip -4 addr show dev "$FCL_TAP" 2>/dev/null | grep -q "inet ${FCL_HOST_IP}/30"; then
    info "${FCL_TAP} already has ${FCL_HOST_IP}/30"
else
    $SUDO ip addr flush dev "$FCL_TAP" 2>/dev/null || true
    $SUDO ip addr add "${FCL_HOST_IP}/30" dev "$FCL_TAP" || die "failed to address ${FCL_TAP}"
    info "assigned ${FCL_HOST_IP}/30"
fi

$SUDO ip link set "$FCL_TAP" up || die "failed to bring up ${FCL_TAP}"

# ------------------------------------------------------------- forwarding ---

if [ "$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null || echo 0)" != 1 ]; then
    warn "net.ipv4.ip_forward is 0 — the guest will have no outbound network"
    warn "run 'make deps' to enable it persistently"
fi

# ---------------------------------------------------------------- rules -----

if [ -z "$IFACE" ]; then
    warn "no default route interface in the host profile — skipping NAT"
    warn "the guest will reach the host but not the internet"
else
    while IFS='|' read -r table chain pos spec; do
        # -C tests for an identical rule, so a re-run adds nothing. Without it
        # the rule set grows by four on every invocation.
        #
        # The exit code is distinguished rather than treated as a boolean:
        # 0 = the rule is present, 1 = absent, anything else = iptables rejected
        # the spec. Treating "2" as "absent" would silently skip a malformed rule
        # and report success — the guest would then have no NAT, or worse, no
        # link-local block, with nothing in the output saying so.
        set +e
        # shellcheck disable=SC2086
        $SUDO iptables -t "$table" -C "$chain" $spec 2>/dev/null
        rc=$?
        set -e
        case "$rc" in
            0) continue ;;
            1) : ;;
            *) die "iptables rejected this rule (exit ${rc}): -t ${table} ${chain} ${spec}" ;;
        esac
        # shellcheck disable=SC2086
        if [ "$pos" = append ]; then
            $SUDO iptables -t "$table" -A "$chain" $spec
        else
            $SUDO iptables -t "$table" -I "$chain" "$pos" $spec
        fi
    done < <(fcl_net_rules "$FCL_TAP" "$FCL_SUBNET" "$IFACE" "$FCL_TAG")
    info "firewall rules installed (tag ${FCL_TAG}, egress via ${IFACE})"
    info "link-local 169.254.0.0/16 blocked — closes cloud metadata credential theft"
fi

# -------------------------------------------------------------- summary -----

printf '\n'
info "slot ${SLOT} network ready"
cat <<EOF

  tap device   ${FCL_TAP}
  host         ${FCL_HOST_IP}/30
  guest        ${FCL_GUEST_IP}/30
  guest mac    ${FCL_MAC}
  egress       ${IFACE:-<none>}

  kernel ip= argument for this slot:
    ip=${FCL_GUEST_IP}::${FCL_HOST_IP}:${FCL_NETMASK}::eth0:off

EOF
printf 'tear down with: make net-down SLOT=%s\n' "$SLOT"
