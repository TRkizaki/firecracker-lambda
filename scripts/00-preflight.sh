#!/usr/bin/env bash
#
# Verify this host can run Firecracker, and write config/host-profile.env.
#
# Read-only. Needs no sudo. Safe to run anywhere, repeatedly.
#
# Checks KVM access, architecture, distribution, capacity, and picks a guest
# network range that does not collide with anything this host already routes.
# Everything it detects is written to config/host-profile.env, which every other
# script and the control plane read — so nothing hard-codes a particular machine.
#
# Exit status: 0 = ready, 1 = something must be fixed first.

set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

load_versions

FAILURES=0
WARNINGS=0

# Each check prints one row and records its result.
#   ok    <label> <detail>
#   bad   <label> <detail> <how to fix>
#   maybe <label> <detail> <note>          (warning; does not block)
row() { printf '  %s %-22s %s\n' "$1" "$2" "$3"; }
ok()    { row "${C_GRN}PASS${C_OFF}" "$1" "$2"; }
bad()   { row "${C_RED}FAIL${C_OFF}" "$1" "$2"; FIXES+=("$3"); FAILURES=$((FAILURES+1)); }
maybe() { row "${C_YEL}WARN${C_OFF}" "$1" "$2"; NOTES+=("$3"); WARNINGS=$((WARNINGS+1)); }

FIXES=()
NOTES=()

printf '%sfirecracker-lambda preflight%s\n' "$C_BLD" "$C_OFF"
printf '%s%s%s\n\n' "$C_DIM" "$(date -Is)" "$C_OFF"

# ---------------------------------------------------------------- platform --

printf '%splatform%s\n' "$C_BLD" "$C_OFF"

ARCH="$(uname -m)"
case "$ARCH" in
    x86_64|aarch64) ok "architecture" "$ARCH" ;;
    *) bad "architecture" "$ARCH (unsupported)" \
           "Firecracker supports x86_64 and aarch64 only. Nothing to do on this machine." ;;
esac

KERNEL="$(uname -r)"
KMAJ=${KERNEL%%.*}; KREST=${KERNEL#*.}; KMIN=${KREST%%.*}
KMIN=${KMIN//[!0-9]/}; KMIN=${KMIN:-0}
if [ "$KMAJ" -gt 4 ] || { [ "$KMAJ" -eq 4 ] && [ "$KMIN" -ge 14 ]; }; then
    ok "host kernel" "$KERNEL"
else
    bad "host kernel" "$KERNEL (need >= 4.14)" "Upgrade the host kernel."
fi

DISTRO_ID=; DISTRO_LIKE=; DISTRO_NAME="unknown"
if [ -r /etc/os-release ]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    DISTRO_ID="${ID:-}"; DISTRO_LIKE="${ID_LIKE:-}"; DISTRO_NAME="${PRETTY_NAME:-$ID}"
fi
case " $DISTRO_ID $DISTRO_LIKE " in
    *" debian "*|*" ubuntu "*) DISTRO_FAMILY=debian ;;
    *" rhel "*|*" fedora "*|*" centos "*) DISTRO_FAMILY=rhel ;;
    *) DISTRO_FAMILY=unknown ;;
esac
if [ "$DISTRO_FAMILY" = unknown ]; then
    maybe "distribution" "$DISTRO_NAME (unrecognised)" \
          "Package installation is not automated for this distribution; install dependencies by hand."
else
    ok "distribution" "$DISTRO_NAME  [$DISTRO_FAMILY]"
fi

# ------------------------------------------------------------------- kvm ----

printf '\n%svirtualization%s\n' "$C_BLD" "$C_OFF"

if grep -qE '^flags.*\b(vmx|svm)\b' /proc/cpuinfo 2>/dev/null; then
    CPUFLAG=$(grep -m1 -oE '\b(vmx|svm)\b' /proc/cpuinfo)
    ok "cpu extensions" "$CPUFLAG"
elif [ "$ARCH" = aarch64 ]; then
    ok "cpu extensions" "aarch64 (EL2)"
else
    bad "cpu extensions" "no vmx/svm" \
        "Enable VT-x/AMD-V in firmware. On a cloud VM you need an instance type that supports nested virtualization; most standard VM types do not."
fi

if [ -e /dev/kvm ]; then
    if [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
        ok "/dev/kvm" "readable and writable"
    else
        bad "/dev/kvm" "exists but not accessible" \
            "sudo setfacl -m u:${USER}:rw /dev/kvm"
    fi
else
    bad "/dev/kvm" "missing" \
        "sudo modprobe kvm_intel  (or kvm_amd). If this is a cloud VM, it may not expose KVM at all; containers never do."
fi

# systemd-detect-virt exits 1 when it finds *no* virtualization, while still
# printing "none" — so the exit status must be swallowed rather than treated as
# an error, or the fallback appends a second "none".
VIRT=""
if command -v systemd-detect-virt >/dev/null 2>&1; then
    VIRT="$(systemd-detect-virt 2>/dev/null || true)"
fi
VIRT="${VIRT:-none}"
if [ "$VIRT" = none ]; then
    ok "virtualization level" "bare metal"
else
    maybe "virtualization level" "nested (inside $VIRT)" \
          "Nested virtualization inflates boot time roughly 2-3x. It works, but measurements taken here are NOT comparable with bare metal. Every recorded number is stamped with this value."
fi

if [ -c /dev/net/tun ]; then
    ok "/dev/net/tun" "present"
else
    bad "/dev/net/tun" "missing" "sudo modprobe tun"
fi

CGROUP_FS="$(stat -fc %T /sys/fs/cgroup 2>/dev/null || echo unknown)"
if [ "$CGROUP_FS" = cgroup2fs ]; then
    ok "cgroups" "v2"
else
    maybe "cgroups" "$CGROUP_FS (not v2)" \
          "Only affects jailer in Phase 2, which wants --cgroup-version 2. Phase 1 is unaffected."
fi

# ----------------------------------------------------------------- tools ----

printf '\n%stools%s\n' "$C_BLD" "$C_OFF"

# Needed right now, and not something a package script installs for you.
for t in curl ip; do
    if command -v "$t" >/dev/null 2>&1; then ok "$t" "$(command -v "$t")"
    else bad "$t" "missing" "Install $t using your distribution's package manager."; fi
done

# Needed by later stages. All installed by scripts/01-install-host-deps.sh.
declare -A TOOL_PKG=(
    [jq]="jq"
    [mkfs.ext4]="e2fsprogs"
    [debugfs]="e2fsprogs"
    [unsquashfs]="squashfs-tools"
    [fakeroot]="fakeroot"
    [socat]="socat"
    [iptables]="iptables"
)
for t in jq mkfs.ext4 debugfs unsquashfs fakeroot socat iptables; do
    if command -v "$t" >/dev/null 2>&1; then
        ok "$t" "$(command -v "$t")"
    else
        bad "$t" "missing (${TOOL_PKG[$t]})" "make deps        # installs ${TOOL_PKG[$t]}"
    fi
done

# Checked by linkage, not by name: Stage D's minimal rootfs has no dynamic loader,
# so a dynamic busybox produces a guest whose shell cannot execute. Distributions
# routinely ship a dynamic busybox with the static build in a separate package.
if BB="$(static_busybox_path)"; then
    ok "busybox (static)" "$BB"
elif command -v busybox >/dev/null 2>&1; then
    bad "busybox (static)" "only a dynamic build at $(command -v busybox)" \
        "make deps        # installs a statically linked busybox"
else
    bad "busybox (static)" "missing" "make deps        # installs a statically linked busybox"
fi

# Deliberately queried via 'rustup toolchain list'. Invoking rustc/cargo inside the
# repository makes rustup honour rust-toolchain.toml and *download* the pinned
# toolchain — a side effect a read-only preflight must not have.
if command -v rustup >/dev/null 2>&1; then
    if rustup toolchain list 2>/dev/null | grep -q "^${RUST_VERSION}"; then
        ok "rust toolchain" "$RUST_VERSION (pinned)"
    else
        maybe "rust toolchain" "$RUST_VERSION not installed" \
              "make toolchain        # installs the pinned toolchain and musl target"
    fi
    if rustup target list --installed 2>/dev/null | grep -q "^${ARCH}-unknown-linux-musl$"; then
        ok "musl target" "${ARCH}-unknown-linux-musl"
    else
        maybe "musl target" "${ARCH}-unknown-linux-musl missing" \
              "make toolchain        # guest binaries must link statically"
    fi
elif command -v rustc >/dev/null 2>&1; then
    maybe "rust toolchain" "rustc present, rustup missing" \
          "rustup is needed to manage the pinned toolchain and the musl target that guest binaries link against."
else
    maybe "rust toolchain" "missing" "make toolchain"
fi

# ---------------------------------------------------------------- capacity --

printf '\n%scapacity%s\n' "$C_BLD" "$C_OFF"

CPUS="$(getconf _NPROCESSORS_ONLN 2>/dev/null || nproc)"
ok "cpus" "$CPUS"

MEM_MIB=$(( $(awk '/MemTotal/{print $2}' /proc/meminfo) / 1024 ))
ok "memory" "${MEM_MIB} MiB"

DISK_MIB=$(( $(df -Pk "$FCL_ROOT" | awk 'NR==2{print $4}') / 1024 ))
if [ "$DISK_MIB" -ge 10240 ]; then
    ok "free disk" "${DISK_MIB} MiB"
else
    maybe "free disk" "${DISK_MIB} MiB (want >= 10240)" \
          "The Python rootfs alone is ~400 MiB, plus the kernel and build artifacts."
fi

# Slot sizing, derived rather than hard-coded.
SLOT_VCPU=1
SLOT_MEM_MIB=128
# Reserve 4 GiB for the host, then bound by memory, by CPU (4:1 oversubscription,
# since slots are mostly idle), and by the 256-slot ceiling of the /30 scheme.
_by_mem=$(( (MEM_MIB - 4096) / SLOT_MEM_MIB )); [ "$_by_mem" -lt 1 ] && _by_mem=1
_by_cpu=$(( CPUS * 4 ))
MAX_SLOTS=$(( _by_mem < _by_cpu ? _by_mem : _by_cpu ))
[ "$MAX_SLOTS" -gt 256 ] && MAX_SLOTS=256
ok "max slots" "$MAX_SLOTS  (${SLOT_VCPU} vcpu / ${SLOT_MEM_MIB} MiB each)"

# ---------------------------------------------------------------- network ---

printf '\n%snetwork%s\n' "$C_BLD" "$C_OFF"

DEFAULT_IFACE="$(ip -4 route show default 2>/dev/null | awk '/default/{print $5; exit}')"
if [ -n "$DEFAULT_IFACE" ]; then
    ok "egress interface" "$DEFAULT_IFACE"
else
    DEFAULT_IFACE=""
    maybe "egress interface" "no default route" \
          "Guests will have no outbound network. The platform still works; functions cannot reach the internet."
fi

IPFWD="$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null || echo 0)"
if [ "$IPFWD" = 1 ]; then
    ok "ip_forward" "enabled"
else
    maybe "ip_forward" "disabled" "make deps        # sets net.ipv4.ip_forward=1 persistently"
fi

# Pick a guest range that does not collide with anything the host already routes.
# Hard-coding a range works until it silently steals a route from a VPN, a Docker
# bridge, or a cloud VPC — a failure that looks like "the VM has no network" but is
# actually "the host lost a route".
GUEST_CIDR_BASE=""
COLLIDED=()
for cand in 172.16 172.20 10.200 192.168.240; do
    probe="${cand}.0.0/16"
    [ "$cand" = "192.168.240" ] && probe="${cand}.0.0/20"
    clash=""
    while read -r net; do
        [ -n "$net" ] || continue
        if cidr_overlaps "$probe" "$net"; then clash="$net"; break; fi
    done < <(host_networks)
    if [ -z "$clash" ]; then GUEST_CIDR_BASE="$cand"; break; fi
    COLLIDED+=("${cand} (clashes with ${clash})")
done

if [ -n "$GUEST_CIDR_BASE" ]; then
    if [ ${#COLLIDED[@]} -gt 0 ]; then
        ok "guest network" "${GUEST_CIDR_BASE}.N.0/30 per slot  ${C_DIM}(skipped: ${COLLIDED[*]})${C_OFF}"
    else
        ok "guest network" "${GUEST_CIDR_BASE}.N.0/30 per slot"
    fi
else
    GUEST_CIDR_BASE="172.16"
    bad "guest network" "every candidate range collides" \
        "All candidates overlap existing routes: ${COLLIDED[*]}. Add a free range to the candidate list in scripts/00-preflight.sh."
fi

# ---------------------------------------------------------------- profile ---

# Written even when checks fail: 01-install-host-deps.sh reads FCL_DISTRO_FAMILY
# from it, and that is exactly the script you run to fix a failure.
PROFILE="${FCL_ROOT}/config/host-profile.env"
mkdir -p "$(dirname "$PROFILE")"
cat > "$PROFILE" <<EOF
# GENERATED by scripts/00-preflight.sh — do not edit.
# Re-run 'make preflight' to regenerate. Manual edits are lost.
# Written $(date -Is)

FCL_ARCH=${ARCH}
FCL_DISTRO_ID=${DISTRO_ID}
FCL_DISTRO_FAMILY=${DISTRO_FAMILY}
FCL_HOST_KERNEL=${KERNEL}

# "none" means bare metal. Anything else means nested virtualization, which
# inflates boot time 2-3x — stamp it on every measurement.
FCL_VIRT=${VIRT}

FCL_CPUS=${CPUS}
FCL_MEM_MIB=${MEM_MIB}
FCL_SLOT_VCPU=${SLOT_VCPU}
FCL_SLOT_MEM_MIB=${SLOT_MEM_MIB}
FCL_MAX_SLOTS=${MAX_SLOTS}

# NAT egress interface, from 'ip route show default'.
FCL_DEFAULT_IFACE=${DEFAULT_IFACE}

# Slot N uses \${FCL_GUEST_CIDR_BASE}.N.0/30 — host .1, guest .2.
# Chosen to not overlap any network this host already routes.
FCL_GUEST_CIDR_BASE=${GUEST_CIDR_BASE}
EOF

# ---------------------------------------------------------------- summary ---

printf '\n%ssummary%s\n' "$C_BLD" "$C_OFF"
printf '  profile written to %s\n' "${PROFILE#"$FCL_ROOT"/}"

if [ ${#NOTES[@]} -gt 0 ]; then
    printf '\n%s%d warning(s)%s\n' "$C_YEL" "$WARNINGS" "$C_OFF"
    for n in "${NOTES[@]}"; do printf '  %s- %s%s\n' "$C_DIM" "$n" "$C_OFF"; done
fi

if [ ${#FIXES[@]} -gt 0 ]; then
    printf '\n%s%d blocker(s) — fix these first:%s\n' "$C_RED" "$FAILURES" "$C_OFF"
    printf '%s\n' "${FIXES[@]}" | sort -u | sed 's/^/  $ /'
    printf '\n'
    exit 1
fi

# Suggest the first step that is not already done, rather than a fixed string that
# goes stale the moment the earlier stages complete.
if [ ! -x "${FCL_ROOT}/bin/firecracker" ]; then
    NEXT="make firecracker"
elif [ ! -f "${FCL_ROOT}/artifacts/${GUEST_KERNEL}" ]; then
    NEXT="make artifacts"
else
    NEXT="make net-up SLOT=0 && make run SLOT=0"
fi
printf '\n%sready.%s  next: %s\n' "$C_GRN" "$C_OFF" "$NEXT"
