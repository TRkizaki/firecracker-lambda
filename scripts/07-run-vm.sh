#!/usr/bin/env bash
#
# Boot or stop the microVM for one slot.
#
#   07-run-vm.sh <slot> [--runtime rust-static|python] [--detach]
#   07-run-vm.sh <slot> --stop
#   07-run-vm.sh <slot> --config-only
#
# Needs no sudo. Firecracker runs as the invoking user: /dev/kvm is reachable by
# ACL and the TAP device is already owned by us (scripts/05-net-up.sh).
#
# The per-slot config is generated from config/vm-base.json with jq, so the
# result is valid JSON by construction rather than by careful quoting.
#
# Specified in docs/05-firecracker-config.md and docs/06-runbook-boot-invoke.md.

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
        --stop)        ACTION=stop ;;
        --config-only) ACTION=config ;;
        --detach)      DETACH=1 ;;
        --runtime)     shift; RUNTIME="${1:-}" ;;
        --runtime=*)   RUNTIME="${1#*=}" ;;
        -*)            die "unknown option: $1" ;;
        *)             SLOT="$1" ;;
    esac
    shift
done

[ -n "$SLOT" ] || die "usage: $(basename "$0") <slot> [--runtime R] [--detach|--stop|--config-only]"
fcl_slot_net "$SLOT"

RUN_DIR="${FCL_ROOT}/run/slot${SLOT}"
API_SOCK="${RUN_DIR}/fc.sock"
VSOCK="${RUN_DIR}/v.sock"
PID_FILE="${RUN_DIR}/fc.pid"
VM_JSON="${RUN_DIR}/vm.json"
FC_BIN="${FCL_ROOT}/bin/firecracker"

# ------------------------------------------------------------------- stop ----

vm_pid() {
    [ -f "$PID_FILE" ] || return 1
    local p; p="$(cat "$PID_FILE" 2>/dev/null || true)"
    [ -n "$p" ] || return 1
    # Confirm the pid is still *our* Firecracker: pid numbers are reused, and
    # signalling an unrelated process because of a stale pidfile would be worse
    # than failing to stop anything.
    grep -qa 'firecracker' "/proc/${p}/cmdline" 2>/dev/null || return 1
    printf '%s\n' "$p"
}

if [ "$ACTION" = stop ]; then
    if pid="$(vm_pid)"; then
        kill -TERM "$pid" 2>/dev/null || true
        for _ in $(seq 1 50); do
            kill -0 "$pid" 2>/dev/null || break
            sleep 0.1
        done
        if kill -0 "$pid" 2>/dev/null; then
            warn "slot ${SLOT} did not exit on SIGTERM; sending SIGKILL"
            kill -KILL "$pid" 2>/dev/null || true
        fi
        info "stopped slot ${SLOT} (pid ${pid})"
    else
        info "slot ${SLOT} is not running"
    fi
    rm -f "$PID_FILE" "$API_SOCK" "$VSOCK" "$VSOCK"_* 2>/dev/null || true
    exit 0
fi

# ------------------------------------------------------------ prerequisites --

[ -x "$FC_BIN" ] || die "bin/firecracker not found — run 'make firecracker'"

case "$RUNTIME" in
    rust-static) IMAGE=rootfs-rust.ext4 ;;
    python)      IMAGE=rootfs-python.ext4 ;;
    *)           die "unknown runtime: ${RUNTIME} (expected rust-static or python)" ;;
esac

KERNEL="${FCL_ROOT}/artifacts/${GUEST_KERNEL}"
ROOTFS="${FCL_ROOT}/artifacts/${IMAGE}"
META="${ROOTFS}.meta"

[ -f "$KERNEL" ] || die "kernel missing: artifacts/${GUEST_KERNEL} — run 'make artifacts'"
[ -f "$ROOTFS" ] || die "image missing: artifacts/${IMAGE} — run 'make artifacts'"
[ -f "$META" ]   || die "image metadata missing: ${META##*/} — rebuild with 'make artifacts'"

# The image describes how to boot itself: INIT is /bin/sh until the agent exists
# (Stage G) and /sbin/fc-agent afterwards, so reading it here means this script
# needs no change when that happens.
#
# Every key is FCL_IMG_-prefixed. An earlier version used bare names and the
# meta's KERNEL= overwrote this script's own $KERNEL, generating a config whose
# kernel path was a bare filename; RUNTIME= collided the same way and would have
# silently overridden the runtime requested on the command line.
# shellcheck disable=SC1090
. "$META"
INIT="${FCL_IMG_INIT:?meta file is missing FCL_IMG_INIT — rebuild with make artifacts}"
HAS_AGENT="${FCL_IMG_HAS_AGENT:-0}"

# Only enforced when actually booting: --config-only exists to inspect the
# generated JSON, which is useful before any networking is set up.
if [ "$ACTION" = run ] && ! ip link show "$FCL_TAP" >/dev/null 2>&1; then
    die "${FCL_TAP} does not exist — run 'make net-up SLOT=${SLOT}' first"
fi

# ------------------------------------------------------------- boot args -----

# Architecture differences are real: aarch64 has no PS/2 controller and uses a
# different serial device. Getting the console wrong yields a VM that boots
# perfectly and prints nothing, which is indistinguishable from a hang.
#
# Deliberately absent: root= and pci=off. Firecracker appends both itself.
case "$FCL_ARCH" in
    x86_64)
        CONSOLE="console=ttyS0"
        LEGACY="i8042.noaux i8042.nomux i8042.nopnp i8042.dumbkbd"
        ;;
    aarch64)
        CONSOLE="console=ttyAMA0"
        LEGACY=""            # no i8042 on this architecture
        ;;
    *) die "unsupported architecture: ${FCL_ARCH}" ;;
esac

IP_ARG="ip=${FCL_GUEST_IP}::${FCL_HOST_IP}:${FCL_NETMASK}::eth0:off"
BOOT_ARGS="${CONSOLE} reboot=k panic=1 ${LEGACY} init=${INIT} ${IP_ARG}"
BOOT_ARGS="$(printf '%s' "$BOOT_ARGS" | tr -s ' ')"

# CPython needs more headroom than a static binary. The floor is raised rather
# than replaced, so a host profile asking for more still wins.
MEM="${FCL_SLOT_MEM_MIB}"
if [ "$RUNTIME" = python ] && [ "$MEM" -lt 256 ]; then
    MEM=256
fi

# --------------------------------------------------------------- generate ----

mkdir -p "$RUN_DIR"

# Firecracker refuses to start when the API socket path already exists, with an
# error naming the path but not the reason. A file left by a SIGKILLed process
# is the usual cause, so they are cleared unconditionally.
if pid="$(vm_pid)"; then
    die "slot ${SLOT} is already running (pid ${pid}) — stop it first"
fi
rm -f "$API_SOCK" "$VSOCK" "$VSOCK"_* 2>/dev/null || true

jq \
  --arg kernel   "$KERNEL" \
  --arg bootargs "$BOOT_ARGS" \
  --arg rootfs   "$ROOTFS" \
  --arg tap      "$FCL_TAP" \
  --arg mac      "$FCL_MAC" \
  --arg vsock    "$VSOCK" \
  --arg log      "${RUN_DIR}/fc.log" \
  --arg metrics  "${RUN_DIR}/metrics.json" \
  --argjson vcpu "$FCL_SLOT_VCPU" \
  --argjson mem  "$MEM" \
  '
  del(._comment)
  | .["boot-source"].kernel_image_path = $kernel
  | .["boot-source"].boot_args         = $bootargs
  | .drives[0].path_on_host            = $rootfs
  | .["machine-config"].vcpu_count     = $vcpu
  | .["machine-config"].mem_size_mib   = $mem
  | .["network-interfaces"][0].host_dev_name = $tap
  | .["network-interfaces"][0].guest_mac     = $mac
  | .vsock.uds_path                    = $vsock
  | .logger.log_path                   = $log
  | .metrics.metrics_path              = $metrics
  ' "${FCL_ROOT}/config/vm-base.json" > "$VM_JSON" \
  || die "failed to generate ${VM_JSON}"

if [ "$ACTION" = config ]; then
    info "wrote ${VM_JSON#"$FCL_ROOT"/}"
    jq . "$VM_JSON"
    exit 0
fi

# -------------------------------------------------------------------- run ----

info "slot ${SLOT}: runtime=${RUNTIME} image=${IMAGE} init=${INIT} mem=${MEM}MiB"
info "guest ${FCL_GUEST_IP} via ${FCL_HOST_IP} on ${FCL_TAP}"
[ "${HAS_AGENT:-0}" = 1 ] || warn "this image has no agent — it boots to a shell (Stage G adds it)"

if [ "$DETACH" -eq 1 ]; then
    setsid "$FC_BIN" --api-sock "$API_SOCK" --config-file "$VM_JSON" \
        > "${RUN_DIR}/console.log" 2>&1 < /dev/null &
    echo $! > "$PID_FILE"
    # Confirm it survived startup. Firecracker exits within milliseconds on a
    # bad config, and reporting "started" for a process that is already gone
    # sends you looking in the wrong place.
    sleep 0.5
    if ! kill -0 "$(cat "$PID_FILE")" 2>/dev/null; then
        rm -f "$PID_FILE"
        err "firecracker exited immediately — console output:"
        sed 's/^/  /' "${RUN_DIR}/console.log" >&2
        exit 1
    fi
    info "detached, pid $(cat "$PID_FILE"), console: run/slot${SLOT}/console.log"
    printf '\nstop with: make stop SLOT=%s\n' "$SLOT"
else
    echo $$ > "$PID_FILE"
    exec "$FC_BIN" --api-sock "$API_SOCK" --config-file "$VM_JSON"
fi
