#!/usr/bin/env bash
#
# Boot one microVM under jailer.
#
#   10-jail-boot.sh <slot> [--runtime R] [--detach] [--stop] [--inspect]
#
# **Needs root**, and that is not an oversight. jailer performs mknod, chown,
# chroot and setns; none of those are available unprivileged. Phase 1's property
# that nothing needed root is genuinely lost here — see docs/12-jailer.md for why
# the trade is still worth making.
#
# What changes for the microVM:
#
#   Phase 1   firecracker runs as your user, with your filesystem and your network
#   Phase 2   firecracker runs as uid 30000 inside a chroot containing a kernel,
#             a rootfs and two device nodes, with a cgroup around it
#
# Specified in docs/12-jailer.md.

set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

load_versions
load_profile

SLOT=""
RUNTIME=rust-static
ACTION=run
DETACH=0

while [ $# -gt 0 ]; do
    case "$1" in
        --stop)      ACTION=stop ;;
        --inspect)   ACTION=inspect ;;
        --detach)    DETACH=1 ;;
        --runtime)   shift; RUNTIME="${1:-}" ;;
        --runtime=*) RUNTIME="${1#*=}" ;;
        -*)          die "unknown option: $1" ;;
        *)           SLOT="$1" ;;
    esac
    shift
done
[ -n "$SLOT" ] || die "usage: $(basename "$0") <slot> [--runtime R] [--detach|--stop|--inspect]"
fcl_slot_net "$SLOT"

# The uid firecracker runs as inside the jail. Deliberately high and unused: it
# must own nothing on this host, so that an attacker who escapes the guest into
# the VMM process inherits no filesystem access at all.
JAIL_UID="${FCL_JAIL_UID:-30000}"
JAIL_GID="${FCL_JAIL_GID:-30000}"

JAIL_ID="fcl-slot${SLOT}"
JAIL_BASE="${FCL_JAIL_BASE:-/srv/jailer}"
# jailer derives this itself from --chroot-base-dir, the exec file's name and
# --id; it is reconstructed here so the host can find the sockets afterwards.
JAIL_ROOT="${JAIL_BASE}/firecracker/${JAIL_ID}/root"

case "$RUNTIME" in
    rust-static) IMAGE=rootfs-rust.ext4 ;;
    python)      IMAGE=rootfs-python.ext4 ;;
    *)           die "unknown runtime: ${RUNTIME}" ;;
esac

KERNEL_SRC="${FCL_ROOT}/artifacts/${GUEST_KERNEL}"
ROOTFS_SRC="${FCL_ROOT}/artifacts/${IMAGE}"
META="${ROOTFS_SRC}.meta"

# ------------------------------------------------------------------ sudo ----

if [ "$(id -u)" -eq 0 ]; then
    SUDO=""
elif command -v sudo >/dev/null 2>&1; then
    SUDO="sudo"
    if ! sudo -n true 2>/dev/null; then
        info "jailer needs root for mknod, chown, chroot and setns"
        sudo -v || die "could not obtain sudo — run 'sudo -v' first, then retry"
    fi
else
    die "this script needs root and sudo is unavailable"
fi

# ------------------------------------------------------------- inspect ------

if [ "$ACTION" = inspect ]; then
    [ -d "$JAIL_ROOT" ] || die "no jail for slot ${SLOT} at ${JAIL_ROOT}"
    info "jail root: ${JAIL_ROOT}"
    $SUDO find "$JAIL_ROOT" -maxdepth 2 -printf '  %M %u:%g %s\t%p\n' 2>/dev/null | sort -k4
    exit 0
fi

# ---------------------------------------------------------------- stop ------

stop_jail() {
    local pid
    pid="$(pgrep -f "jailer .*--id ${JAIL_ID}( |$)" | head -1 || true)"
    [ -n "$pid" ] || pid="$(pgrep -f "firecracker .*${JAIL_ID}" | head -1 || true)"
    if [ -n "$pid" ]; then
        $SUDO kill -TERM "$pid" 2>/dev/null || true
        for _ in $(seq 1 30); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
        kill -0 "$pid" 2>/dev/null && $SUDO kill -KILL "$pid" 2>/dev/null || true
        info "stopped slot ${SLOT} (pid ${pid})"
    else
        info "slot ${SLOT} is not running"
    fi
    # The jail is root-owned, so removing it needs root too. Left behind, a stale
    # jail makes the next run's hardlinks fail with EEXIST.
    pkill -f "UNIX-LISTEN:${JAIL_BASE}/firecracker/${JAIL_ID}/root/run/v.sock_51" 2>/dev/null || true
    rm -f "${FCL_ROOT}/run/jail-slot${SLOT}.ready" 2>/dev/null || true
    [ -d "${JAIL_BASE}/firecracker/${JAIL_ID}" ] \
        && $SUDO rm -rf "${JAIL_BASE}/firecracker/${JAIL_ID}" \
        && info "removed jail ${JAIL_ID}"
    return 0
}

if [ "$ACTION" = stop ]; then
    stop_jail
    exit 0
fi

# ------------------------------------------------------------ prepare -------

for f in "${FCL_ROOT}/bin/jailer" "${FCL_ROOT}/bin/firecracker" "$KERNEL_SRC" "$ROOTFS_SRC" "$META"; do
    [ -e "$f" ] || die "missing $f — run 'make firecracker artifacts'"
done
ip link show "$FCL_TAP" >/dev/null 2>&1 \
    || die "${FCL_TAP} does not exist — run 'make net-up SLOT=${SLOT} OWNER=${JAIL_UID}' first"

# Opening a persistent TAP requires being its owner, and firecracker is about to
# become uid ${JAIL_UID}. Checked here because the failure otherwise surfaces as
# "Operation not permitted" from deep inside firecracker's device setup, naming
# the interface but not the reason.
TAP_UID="$(cat "/sys/class/net/${FCL_TAP}/owner" 2>/dev/null || echo -1)"
if [ "$TAP_UID" != "$JAIL_UID" ]; then
    die "${FCL_TAP} is owned by uid ${TAP_UID}, but the jail runs as ${JAIL_UID}.
       A jailed slot needs a TAP owned by its own uid:
         make net-down SLOT=${SLOT}
         make net-up   SLOT=${SLOT} OWNER=${JAIL_UID}"
fi

# shellcheck disable=SC1090
. "$META"
INIT="${FCL_IMG_INIT:?meta is missing FCL_IMG_INIT — rebuild with make artifacts}"

stop_jail >/dev/null 2>&1 || true

# jailer creates this itself, but the kernel, rootfs and config must be in place
# *before* it execs firecracker — and jailer offers no hook between the two. So
# the directory is pre-created and populated, and jailer then adopts it.
$SUDO mkdir -p "${JAIL_ROOT}/run"

# Hardlinks, not copies. A copy would mean 43 MiB of kernel plus up to 563 MiB of
# rootfs *per slot*; a hardlink is one inode shared by every jail, which is safe
# precisely because the rootfs is mounted read-only.
#
# Note what is deliberately NOT done: chown. These are hardlinks to the real
# artifacts, so chowning them would change the originals' ownership. The files
# are world-readable, which is all uid 30000 needs.
$SUDO ln -f "$KERNEL_SRC" "${JAIL_ROOT}/vmlinux"
$SUDO ln -f "$ROOTFS_SRC" "${JAIL_ROOT}/rootfs.ext4"

# Every path here is relative to the jail root, because firecracker is chrooted
# before it reads this file.
BOOT_ARGS="console=ttyS0 reboot=k panic=1 init=${INIT} ip=${FCL_GUEST_IP}::${FCL_HOST_IP}:${FCL_NETMASK}::eth0:off"
[ "$FCL_ARCH" = x86_64 ] && \
    BOOT_ARGS="console=ttyS0 reboot=k panic=1 i8042.noaux i8042.nomux i8042.nopnp i8042.dumbkbd init=${INIT} ip=${FCL_GUEST_IP}::${FCL_HOST_IP}:${FCL_NETMASK}::eth0:off"
[ "$FCL_ARCH" = aarch64 ] && BOOT_ARGS="${BOOT_ARGS/console=ttyS0/console=ttyAMA0}"

MEM="${FCL_SLOT_MEM_MIB}"
[ "$RUNTIME" = python ] && [ "$MEM" -lt 256 ] && MEM=256

$SUDO tee "${JAIL_ROOT}/vm.json" >/dev/null <<EOF
{
  "boot-source": { "kernel_image_path": "/vmlinux", "boot_args": "${BOOT_ARGS}" },
  "drives": [{ "drive_id": "rootfs", "path_on_host": "/rootfs.ext4",
               "is_root_device": true, "is_read_only": true }],
  "machine-config": { "vcpu_count": ${FCL_SLOT_VCPU}, "mem_size_mib": ${MEM},
                      "smt": false, "track_dirty_pages": true },
  "network-interfaces": [{ "iface_id": "eth0", "guest_mac": "${FCL_MAC}",
                           "host_dev_name": "${FCL_TAP}" }],
  "vsock": { "guest_cid": 3, "uds_path": "/run/v.sock" }
}
EOF

# The config must be readable by the jailed uid; the run directory must be
# writable by *both* it and this user, because firecracker creates the vsock and
# API sockets there while the host has to bind the readiness listener alongside
# them. 0777 is the blunt version of that and is revisited in Stage K, where a
# shared group replaces it.
$SUDO chown "${JAIL_UID}:${JAIL_GID}" "${JAIL_ROOT}/vm.json"
$SUDO chmod 0644 "${JAIL_ROOT}/vm.json"
$SUDO chown "${JAIL_UID}:${JAIL_GID}" "${JAIL_ROOT}/run"
$SUDO chmod 0777 "${JAIL_ROOT}/run"

info "jail ${JAIL_ID} prepared at ${JAIL_ROOT}"
info "  kernel and rootfs hardlinked (no copy, no chown)"
info "  firecracker will run as ${JAIL_UID}:${JAIL_GID}"

# ---------------------------------------------------------------- boot ------

# --cgroup-version 2 is mandatory here: jailer defaults to v1, and this host is
# cgroup2fs. Without it the jailer fails setting up the cgroup hierarchy.
JAILER_ARGS=(
    --id "$JAIL_ID"
    --exec-file "${FCL_ROOT}/bin/firecracker"
    --uid "$JAIL_UID" --gid "$JAIL_GID"
    --chroot-base-dir "$JAIL_BASE"
    --cgroup-version 2
)

# The agent announces readiness by connecting *out* on vsock port 51, and treats
# a refused connection as fatal — correctly, since a slot nobody is listening to
# cannot be dispatched to. So the listener must exist before the VM starts.
#
# Under jailer the socket lives inside the chroot, which is why run/ is
# world-writable: firecracker (uid 30000) creates v.sock there while this user
# has to bind v.sock_51 alongside it.
READY_LOG="${FCL_ROOT}/run/jail-slot${SLOT}.ready"
READY_ERR="${FCL_ROOT}/run/jail-slot${SLOT}.listener.err"
READY_SOCK="${JAIL_ROOT}/run/v.sock_51"
rm -f "$READY_LOG" "$READY_ERR"
$SUDO rm -f "$READY_SOCK"

command -v socat >/dev/null 2>&1 || die "socat is required to receive the readiness announcement — run 'make deps'"

# stderr is captured, not discarded. An earlier version sent it to /dev/null, so
# a listener that failed to bind was indistinguishable from one that bound and
# heard nothing — and the only visible symptom was the guest reporting
# ECONNRESET, which it reports either way.
# perm=0666 is load-bearing. connect(2) on an AF_UNIX socket requires *write*
# permission on the socket file, and socat would otherwise create it 0755 owned
# by this user — leaving the jailed firecracker (uid 30000) with r-x and no way
# to connect. It then resets the guest's vsock connection, and the guest reports
# ECONNRESET, which is the same thing it reports when the socket is missing
# entirely.
socat -u "UNIX-LISTEN:${READY_SOCK},fork,perm=0666" - > "$READY_LOG" 2> "$READY_ERR" &
READY_PID=$!
# shellcheck disable=SC2064
trap "kill ${READY_PID} 2>/dev/null || true" EXIT
sleep 0.5

# Verified rather than assumed: if the socket is not there, the VM is about to
# boot into a guaranteed failure, and it is far cheaper to say so now.
if [ ! -S "$READY_SOCK" ]; then
    err "the readiness listener did not bind ${READY_SOCK}"
    [ -s "$READY_ERR" ] && sed 's/^/    /' "$READY_ERR" >&2
    err "jail run dir: $($SUDO stat -c '%A %U:%G' "${JAIL_ROOT}/run" 2>/dev/null || echo unknown)"
    err "this user:    $(id -un) (uid $(id -u))"
    exit 1
fi

# Existence is not enough. An earlier version checked only that the socket was
# there, booted, and watched the guest fail with ECONNRESET anyway — because the
# socket was 0755 and uid ${JAIL_UID} cannot connect to that. The postcondition
# that matters is "the jailed uid can use it", not "it exists".
SOCK_MODE="$(stat -c '%a' "$READY_SOCK" 2>/dev/null || echo '?')"
case "$SOCK_MODE" in
    *6|*7) : ;;   # world-writable: the jailed uid can connect
    *)
        err "${READY_SOCK} is mode ${SOCK_MODE}; uid ${JAIL_UID} cannot connect to it"
        err "connect(2) on a unix socket needs write permission on the socket file"
        exit 1
        ;;
esac
info "readiness listener bound at run/v.sock_51 (mode ${SOCK_MODE})" 

info "starting jailer"
if [ "$DETACH" -eq 1 ]; then
    $SUDO "${FCL_ROOT}/bin/jailer" "${JAILER_ARGS[@]}" \
        -- --config-file /vm.json --api-sock /run/fc.sock \
        > "${FCL_ROOT}/run/jail-slot${SLOT}.log" 2>&1 &
    sleep 2.5
    if pgrep -f "firecracker.*--config-file /vm.json" >/dev/null 2>&1; then
        info "running; console: run/jail-slot${SLOT}.log"
        if [ -s "$READY_LOG" ]; then
            info "agent ready: $(tr -d '\r' < "$READY_LOG" | head -1)"
        else
            warn "no readiness announcement yet — check run/jail-slot${SLOT}.log"
        fi
        printf '\n'
        info "isolation now in effect:"
        # Matched on argv[0] being exactly "/firecracker" — the *chrooted* path.
        # A looser pattern also matches the two sudo wrappers, whose command
        # lines contain "firecracker" and "--config-file /vm.json" as arguments,
        # and reports their uid (root) instead. That reads as a failed uid drop
        # when the drop in fact worked.
        FC_PID="$(pgrep -f '^/firecracker --id' | head -1)"
        if [ -n "$FC_PID" ]; then
            printf '  firecracker uid  %s\n' "$(ps -o user= -p "$FC_PID" | tr -d ' ')"
            printf '  argv[0]          %s\n' "$(tr '\0' ' ' < "/proc/${FC_PID}/cmdline" | awk '{print $1}')"
            printf '  chroot           %s\n' "$($SUDO readlink "/proc/${FC_PID}/root" 2>/dev/null || echo '<unreadable>')"
        else
            warn "could not locate the jailed firecracker process"
        fi
        printf '  jail contents    %s\n' "$($SUDO ls "$JAIL_ROOT" | tr '\n' ' ')"
        # The listener is deliberately left running: killing it would close the
        # vsock path the control plane uses.
        trap - EXIT
        printf '\nstop with: make jail-stop SLOT=%s\n' "$SLOT"
    else
        err "firecracker did not survive startup:"
        sed 's/^/  /' "${FCL_ROOT}/run/jail-slot${SLOT}.log" >&2
        exit 1
    fi
else
    exec $SUDO "${FCL_ROOT}/bin/jailer" "${JAILER_ARGS[@]}" \
        -- --config-file /vm.json --api-sock /run/fc.sock
fi
