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
