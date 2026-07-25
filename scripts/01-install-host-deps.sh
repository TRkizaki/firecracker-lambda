#!/usr/bin/env bash
#
# Install the host packages later stages need, and enable IPv4 forwarding.
#
# Needs sudo. Idempotent: installs only what is missing, and prints the plan
# before doing anything.
#
# Package selection dispatches on FCL_DISTRO_FAMILY from config/host-profile.env,
# so run 'make preflight' first.

set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

load_profile

SYSCTL_CONF=/etc/sysctl.d/99-firecracker.conf

# ------------------------------------------------------------------ sudo ----

if [ "$(id -u)" -eq 0 ]; then
    SUDO=""
elif command -v sudo >/dev/null 2>&1; then
    SUDO="sudo"
else
    die "this script needs root and sudo is not available — run it as root"
fi

# --------------------------------------------------------------- packages ---

# tool -> package. The tool name is what we probe for; the package is what we
# install. Two tools come from the same package (e2fsprogs), which is why the
# mapping is per-tool rather than a flat package list.
declare -A PKG_DEBIAN=(
    [jq]=jq
    [mkfs.ext4]=e2fsprogs
    [debugfs]=e2fsprogs
    [unsquashfs]=squashfs-tools
    [fakeroot]=fakeroot
    [socat]=socat
    [iptables]=iptables
    [setfacl]=acl
    [ip]=iproute2
    [curl]=curl
)
declare -A PKG_RHEL=(
    [jq]=jq
    [mkfs.ext4]=e2fsprogs
    [debugfs]=e2fsprogs
    [unsquashfs]=squashfs-tools
    [fakeroot]=fakeroot
    [socat]=socat
    [iptables]=iptables
    [setfacl]=acl
    [ip]=iproute
    [curl]=curl
)

# Which package provides a *static* busybox. The linkage check itself lives in
# lib.sh as static_busybox_path(), shared with preflight.
BUSYBOX_PKG_debian=busybox-static
BUSYBOX_PKG_rhel=busybox


case "${FCL_DISTRO_FAMILY:-unknown}" in
    debian)
        declare -n PKGMAP=PKG_DEBIAN
        UPDATE=($SUDO apt-get update -qq)
        INSTALL=($SUDO apt-get install -y --no-install-recommends)
        ;;
    rhel)
        declare -n PKGMAP=PKG_RHEL
        UPDATE=(true)
        INSTALL=($SUDO dnf install -y)
        ;;
    *)
        err "package installation is not automated for this distribution"
        err "install these by hand, then re-run 'make preflight':"
        err "  jq  e2fsprogs  squashfs-tools  fakeroot  socat  iptables  acl  iproute2  curl  busybox (static)"
        exit 1
        ;;
esac

# Deduplicated with an associative array rather than `| sort -u`, because two tools
# map to the same package (e2fsprogs) and a pipeline here is a trap: given an empty
# list, `grep -v` matches nothing, exits 1, and `set -o pipefail` turns that into a
# silent abort of the entire script — precisely when there is nothing to do.
declare -A _seen=()
MISSING=()
want_pkg() {
    [ -n "${_seen[$1]:-}" ] && return 0
    _seen[$1]=1
    MISSING+=("$1")
}

for tool in "${!PKGMAP[@]}"; do
    command -v "$tool" >/dev/null 2>&1 || want_pkg "${PKGMAP[$tool]}"
done

# Checked by linkage, not by name — see static_busybox_path above.
BB_PKG_VAR="BUSYBOX_PKG_${FCL_DISTRO_FAMILY}"
BUSYBOX_PKG="${!BB_PKG_VAR:-busybox}"
static_busybox_path >/dev/null || want_pkg "$BUSYBOX_PKG"

# ------------------------------------------------------------------ plan ----

info "distribution: ${FCL_DISTRO_ID} [${FCL_DISTRO_FAMILY}]"

if [ ${#MISSING[@]} -eq 0 ]; then
    info "packages: nothing to install"
else
    info "packages to install: ${MISSING[*]}"
fi

NEED_SYSCTL=0
if [ "$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null || echo 0)" != 1 ] \
   || [ ! -f "$SYSCTL_CONF" ]; then
    NEED_SYSCTL=1
    info "will enable net.ipv4.ip_forward via ${SYSCTL_CONF}"
fi

if [ ${#MISSING[@]} -eq 0 ] && [ "$NEED_SYSCTL" -eq 0 ]; then
    printf '\n%salready up to date.%s\n' "$C_GRN" "$C_OFF"
    exit 0
fi

[ -n "$SUDO" ] && info "this needs sudo"
printf '\n'

# --------------------------------------------------------------- install ----

if [ ${#MISSING[@]} -gt 0 ]; then
    "${UPDATE[@]}"
    "${INSTALL[@]}" "${MISSING[@]}"
fi

# ---------------------------------------------------------------- sysctl ----

# Guests reach the internet through NAT on the host, which requires forwarding.
# Written to a file under /etc/sysctl.d rather than set with 'sysctl -w' so it
# survives a reboot — otherwise guest networking breaks the next time you boot,
# with no obvious connection to this step.
if [ "$NEED_SYSCTL" -eq 1 ]; then
    printf '# Required for microVM guest egress via NAT. See scripts/05-net-up.sh\nnet.ipv4.ip_forward = 1\n' \
        | $SUDO tee "$SYSCTL_CONF" >/dev/null
    $SUDO sysctl -q -p "$SYSCTL_CONF"
    info "net.ipv4.ip_forward = $(cat /proc/sys/net/ipv4/ip_forward)"
fi

# ---------------------------------------------------------------- verify ----

printf '\n'
FAILED=0
for tool in "${!PKGMAP[@]}"; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        err "still missing after install: $tool (${PKGMAP[$tool]})"
        FAILED=1
    fi
done

if bb="$(static_busybox_path)"; then
    info "static busybox at ${bb} — usable for the minimal rootfs"
else
    err "no statically linked busybox found after installing ${BUSYBOX_PKG}"
    err "Stage D needs one to build the minimal rootfs. Checked:"
    err "  /bin/busybox /usr/bin/busybox /sbin/busybox /usr/sbin/busybox"
    if command -v busybox >/dev/null 2>&1; then
        err "a *dynamic* busybox exists at $(command -v busybox) — that one cannot be used"
    fi
    FAILED=1
fi

[ "$FAILED" -eq 0 ] || die "some packages did not install"

printf '\n%sdone.%s  next: make toolchain\n' "$C_GRN" "$C_OFF"
