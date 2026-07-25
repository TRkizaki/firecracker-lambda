#!/usr/bin/env bash
#
# Remove the TAP device and firewall rules for one slot.
#
#   06-net-down.sh <slot> [--all]
#
# Needs sudo. Idempotent: running it for a slot that is already down is a no-op,
# which matters because an interrupted run leaves rules behind and re-running
# this is the fix.
#
# Deleting a TAP device does NOT remove its firewall rules. Left alone they
# accumulate silently across runs until the FORWARD chain has hundreds of stale
# entries. Removing them explicitly is the only way to leave the host as found.
#
# Specified in docs/04-networking.md.

set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

load_profile

ALL=0
SLOT=""
for arg in "$@"; do
    case "$arg" in
        --all) ALL=1 ;;
        *)     SLOT="$arg" ;;
    esac
done

if [ "$ALL" -eq 0 ] && [ -z "$SLOT" ]; then
    die "usage: $(basename "$0") <slot> | --all"
fi

# ------------------------------------------------------------------ sudo ----

if [ "$(id -u)" -eq 0 ]; then
    SUDO=""
elif command -v sudo >/dev/null 2>&1; then
    SUDO="sudo"
    if ! sudo -n true 2>/dev/null; then
        info "removing network state needs root"
        sudo -v || die "could not obtain sudo — run 'sudo -v' first, then retry"
    fi
else
    die "this script needs root and sudo is not available"
fi

IFACE="${FCL_DEFAULT_IFACE:-}"
REMOVED=0

teardown_slot() {
    local slot="$1"
    fcl_slot_net "$slot"

    local found=0

    # Rules first, device second. A rule referencing a deleted interface is
    # harder to reason about than one whose interface still exists.
    if [ -n "$IFACE" ]; then
        while IFS='|' read -r table chain pos spec; do
            # Deleted repeatedly, because -D removes only the first match and an
            # earlier interrupted run may have left duplicates. The guard bounds
            # it in case -C keeps succeeding for a rule -D will not remove.
            local guard=0 rc
            while :; do
                set +e
                # shellcheck disable=SC2086
                $SUDO iptables -t "$table" -C "$chain" $spec 2>/dev/null
                rc=$?
                set -e
                [ "$rc" -eq 0 ] || break     # 1 = gone, anything else = not ours to fix
                # shellcheck disable=SC2086
                $SUDO iptables -t "$table" -D "$chain" $spec 2>/dev/null || break
                found=1
                guard=$((guard + 1))
                [ "$guard" -lt 32 ] || { warn "gave up removing duplicates of: ${spec}"; break; }
            done
        done < <(fcl_net_rules "$FCL_TAP" "$FCL_SUBNET" "$IFACE" "$FCL_TAG")
        [ "$found" -eq 1 ] && info "removed firewall rules for slot ${slot}"
    fi

    if ip link show "$FCL_TAP" >/dev/null 2>&1; then
        $SUDO ip link del "$FCL_TAP" || die "failed to delete ${FCL_TAP}"
        info "deleted ${FCL_TAP}"
        found=1
    fi

    if [ "$found" -eq 1 ]; then
        REMOVED=$((REMOVED + 1))
    else
        info "slot ${slot} was already down"
    fi
}

if [ "$ALL" -eq 1 ]; then
    # Driven by what actually exists, so slots created by an earlier run with a
    # different profile are still found.
    mapfile -t taps < <(ip -o link show 2>/dev/null | grep -oE 'fc-tap[0-9]+' | sort -u)
    if [ "${#taps[@]}" -eq 0 ]; then
        info "no fc-tap devices present"
    fi
    for t in "${taps[@]:-}"; do
        [ -n "$t" ] || continue
        teardown_slot "${t#fc-tap}"
    done
else
    teardown_slot "$SLOT"
fi

# ---------------------------------------------------------- leak checks -----

printf '\n'
info "leak check"

leaks=0

taps_left="$(ip -o link show 2>/dev/null | grep -oE 'fc-tap[0-9]+' | sort -u | tr '\n' ' ' || true)"
if [ -n "${taps_left// /}" ]; then
    printf '  tap devices still present: %s\n' "$taps_left"
    [ "$ALL" -eq 1 ] && leaks=1
else
    printf '  no fc-tap devices\n'
fi

# Stale rules are found by tag, not by reconstructing specs — so rules left by a
# previous run whose profile has since changed are still detected.
#
# "Could not look" must never be reported as "nothing found". Without this
# distinction the check prints a clean bill of health whenever it lacks the
# privilege to read the ruleset at all, which is precisely when a leak would go
# unnoticed.
if saved="$($SUDO iptables-save 2>/dev/null)" && [ -n "$saved" ]; then
    tagged="$(printf '%s\n' "$saved" | grep -- '--comment fcl-slot' || true)"
    stale="$(printf '%s' "$tagged" | grep -c . || true)"
    if [ "${stale:-0}" -gt 0 ] && [ "$ALL" -eq 1 ]; then
        printf '  %s firewall rule(s) still tagged fcl-slot*\n' "$stale"
        printf '%s\n' "$tagged" | sed 's/^/    /'
        leaks=1
    elif [ "${stale:-0}" -gt 0 ]; then
        printf '  %s rule(s) remain for other slots (expected)\n' "$stale"
    else
        printf '  no fcl-slot firewall rules\n'
    fi
else
    printf '  %scould not read the firewall ruleset — leak check INCOMPLETE%s\n' "$C_YEL" "$C_OFF"
    printf '    re-run with working sudo to verify nothing was left behind\n'
    leaks=1
fi

orphans="$(pgrep -a firecracker 2>/dev/null || true)"
if [ -n "$orphans" ]; then
    printf '  orphan firecracker processes:\n%s\n' "$orphans" | sed 's/^/    /'
    leaks=1
else
    printf '  no orphan firecracker processes\n'
fi

printf '\n'
if [ "$leaks" -eq 1 ]; then
    warn "something was left behind — see above"
    exit 1
fi
printf '%sdone.%s\n' "$C_GRN" "$C_OFF"
