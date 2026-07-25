#!/usr/bin/env bash
# Shared helpers. Sourced by every script in scripts/ — not executable on its own.

# Resolve the repository root regardless of where a script is invoked from.
FCL_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export FCL_ROOT

# ---------------------------------------------------------------- output ----

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    C_RED=$'\033[31m'; C_GRN=$'\033[32m'; C_YEL=$'\033[33m'
    C_BLU=$'\033[34m'; C_DIM=$'\033[2m';  C_BLD=$'\033[1m'; C_OFF=$'\033[0m'
else
    C_RED=; C_GRN=; C_YEL=; C_BLU=; C_DIM=; C_BLD=; C_OFF=
fi

info()  { printf '%s==>%s %s\n' "$C_BLU" "$C_OFF" "$*"; }
warn()  { printf '%swarn:%s %s\n' "$C_YEL" "$C_OFF" "$*" >&2; }
err()   { printf '%serror:%s %s\n' "$C_RED" "$C_OFF" "$*" >&2; }
die()   { err "$*"; exit 1; }

# ------------------------------------------------------------- versions -----

# Load the single source of truth for pinned versions.
load_versions() {
    local f="${FCL_ROOT}/VERSIONS"
    [ -f "$f" ] || die "missing $f"
    # shellcheck disable=SC1090
    set -a; . "$f"; set +a
}

# Load the host profile written by 00-preflight.sh.
load_profile() {
    local f="${FCL_ROOT}/config/host-profile.env"
    [ -f "$f" ] || die "missing $f — run 'make preflight' first"
    # shellcheck disable=SC1090
    set -a; . "$f"; set +a
}

# ---------------------------------------------------------------- protocol --

# Must match crates/proto/src/lib.rs. Duplicated because a shell script cannot
# read Rust constants; kept adjacent to a comment saying so, because two
# definitions of one number is exactly how protocols drift.
FCL_HOST_CID=2       # reserved by the vsock specification
FCL_PORT_READY=51    # guest -> host, readiness announcement
FCL_PORT_INVOKE=52   # host -> guest, invocations and health checks

# ------------------------------------------------------------ slot network --

# Derive every per-slot network value from the slot index and the host profile.
# Sets: FCL_TAP FCL_HOST_IP FCL_GUEST_IP FCL_SUBNET FCL_NETMASK FCL_MAC FCL_TAG
#
# Slot N gets its own /30 — network, host, guest, broadcast, and nothing else.
# There is no shared bridge, so slots have no route or ARP path to one another.
fcl_slot_net() {
    local slot="$1"

    case "$slot" in
        ''|*[!0-9]*) die "slot must be a number, got: ${slot}" ;;
    esac
    [ "$slot" -ge 0 ] && [ "$slot" -le 255 ] \
        || die "slot must be 0-255 (the /30 scheme allows 256 per host), got: ${slot}"

    [ -n "${FCL_GUEST_CIDR_BASE:-}" ] || die "FCL_GUEST_CIDR_BASE unset — run 'make preflight'"

    FCL_TAP="fc-tap${slot}"
    FCL_HOST_IP="${FCL_GUEST_CIDR_BASE}.${slot}.1"
    FCL_GUEST_IP="${FCL_GUEST_CIDR_BASE}.${slot}.2"
    FCL_SUBNET="${FCL_GUEST_CIDR_BASE}.${slot}.0/30"
    FCL_NETMASK="255.255.255.252"
    # Locally-administered range, derived from the slot index: deterministic and
    # collision-free without any allocation state.
    FCL_MAC="$(printf '06:00:AC:10:00:%02x' $((slot + 2)))"
    # Tags every firewall rule this slot owns, so teardown removes exactly what
    # setup added even if the host profile changed in between.
    FCL_TAG="fcl-slot${slot}"
}

# Emit this slot's firewall rules, one per line, as:
#     <table>|<chain>|<position>|<spec…>
#
# Both 05-net-up.sh and 06-net-down.sh read from here, so a rule can never be
# added in one place and removed differently in the other.
#
# Position matters: the link-local DROP must precede the ACCEPT rules, or guest
# traffic to the cloud metadata service is accepted before it is ever dropped.
fcl_net_rules() {
    local tap="$1" subnet="$2" iface="$3" tag="$4"
    printf '%s\n' \
      "filter|FORWARD|1|-i ${tap} -d 169.254.0.0/16 -m comment --comment ${tag} -j DROP" \
      "filter|FORWARD|2|-i ${tap} -o ${iface} -m comment --comment ${tag} -j ACCEPT" \
      "filter|FORWARD|3|-i ${iface} -o ${tap} -m conntrack --ctstate RELATED,ESTABLISHED -m comment --comment ${tag} -j ACCEPT" \
      "nat|POSTROUTING|append|-s ${subnet} -o ${iface} -m comment --comment ${tag} -j MASQUERADE"
}

# ------------------------------------------------------------- busybox ------

# Print the path of a statically linked busybox, or fail.
#
# Stage D builds the minimal rootfs around busybox and it must be *static*: that
# image has no dynamic loader, so a dynamic busybox yields a guest whose shell
# cannot execute at all. Distributions commonly ship a dynamic /usr/bin/busybox
# with the static build in a separate package, so `command -v busybox` is the
# wrong test — linkage is what matters, not presence.
static_busybox_path() {
    local p out
    for p in /bin/busybox /usr/bin/busybox /sbin/busybox /usr/sbin/busybox; do
        [ -x "$p" ] || continue
        # ldd exits 1 for a static binary, so capture its output before matching.
        # `ldd … | grep -q` under `set -o pipefail` fails even when grep matches,
        # reporting every static binary as dynamic — the opposite of the truth.
        out="$(ldd "$p" 2>&1 || true)"
        case "$out" in
            # glibc phrases it the first way; musl and some toolchains the second.
            *'not a dynamic executable'*|*'statically linked'*)
                printf '%s\n' "$p"
                return 0
                ;;
        esac
    done
    return 1
}

# --------------------------------------------------------------- ipv4 -------

# Dotted quad -> unsigned 32-bit integer.
ip_to_int() {
    local IFS=. a b c d
    read -r a b c d <<< "$1"
    echo $(( (a << 24) | (b << 16) | (c << 8) | d ))
}

# Unsigned 32-bit integer -> dotted quad.
int_to_ip() {
    local i=$1
    echo "$(( (i >> 24) & 255 )).$(( (i >> 16) & 255 )).$(( (i >> 8) & 255 )).$(( i & 255 ))"
}

# First address of a CIDR, as an integer.
cidr_first() {
    local ip=${1%/*} prefix=${1#*/}
    local base mask
    base=$(ip_to_int "$ip")
    # A /0 mask would overflow the shift, so special-case it.
    if [ "$prefix" -eq 0 ]; then mask=0; else mask=$(( (0xFFFFFFFF << (32 - prefix)) & 0xFFFFFFFF )); fi
    echo $(( base & mask ))
}

# Last address of a CIDR, as an integer.
cidr_last() {
    local prefix=${1#*/}
    local first size
    first=$(cidr_first "$1")
    size=$(( prefix == 0 ? 4294967296 : (1 << (32 - prefix)) ))
    echo $(( first + size - 1 ))
}

# True when two CIDRs share any address.
cidr_overlaps() {
    local a_lo a_hi b_lo b_hi
    a_lo=$(cidr_first "$1"); a_hi=$(cidr_last "$1")
    b_lo=$(cidr_first "$2"); b_hi=$(cidr_last "$2")
    [ "$a_lo" -le "$b_hi" ] && [ "$b_lo" -le "$a_hi" ]
}

# Every IPv4 network the host already knows about, one CIDR per line.
# Both routes and interface addresses: an address can exist without a route.
host_networks() {
    {
        ip -4 route show table all 2>/dev/null | awk '{print $1}'
        ip -4 addr show 2>/dev/null | awk '/inet /{print $2}'
    } | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(/[0-9]+)?$' \
      | sed 's|^\([0-9.]*\)$|\1/32|' \
      | sort -u
}
