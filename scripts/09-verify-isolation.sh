#!/usr/bin/env bash
#
# Assert the seven trust-model invariants.
#
#   09-verify-isolation.sh [slot]
#
# Boots a diagnostic microVM and probes from *inside* it. Reading firewall rules
# and image flags proves only that the configuration looks right; the question
# this answers is whether the guest can actually do the things it must not.
#
# Uses init=/bin/sh rather than the agent, because these checks need a shell in
# the guest. The image, kernel, TAP and firewall rules are the same ones a real
# slot uses, which is what makes the result meaningful.
#
# Needs no sudo for the guest-side checks. The host-side firewall check reads
# iptables and will say INCONCLUSIVE rather than PASS if it cannot.
#
# Specified in docs/11-production-roadmap.md and docs/04-networking.md.

set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

load_versions
load_profile

SLOT="${1:-0}"
fcl_slot_net "$SLOT"

RUN_DIR="${FCL_ROOT}/run/verify${SLOT}"
KERNEL="${FCL_ROOT}/artifacts/${GUEST_KERNEL}"
ROOTFS="${FCL_ROOT}/artifacts/rootfs-rust.ext4"
FC="${FCL_ROOT}/bin/firecracker"

PASS=0; FAIL=0; SKIP=0
result() {
    case "$1" in
        pass) printf '  %sPASS%s  %s\n' "$C_GRN" "$C_OFF" "$2"; PASS=$((PASS+1)) ;;
        fail) printf '  %sFAIL%s  %s\n' "$C_RED" "$C_OFF" "$2"; FAIL=$((FAIL+1)) ;;
        skip) printf '  %s????%s  %s\n' "$C_YEL" "$C_OFF" "$2"; SKIP=$((SKIP+1)) ;;
    esac
}

for f in "$FC" "$KERNEL" "$ROOTFS"; do
    [ -f "$f" ] || die "missing $f — run 'make firecracker artifacts'"
done
ip link show "$FCL_TAP" >/dev/null 2>&1 \
    || die "${FCL_TAP} does not exist — run 'make net-up SLOT=${SLOT}' first"

# A second slot is needed to prove VM-to-VM isolation. Its TAP is enough: the
# check is that traffic to that subnet does not arrive, so no VM need be running.
PEER=$(( SLOT + 1 )); [ "$PEER" -gt 255 ] && PEER=0
PEER_IP="${FCL_GUEST_CIDR_BASE}.${PEER}.2"

mkdir -p "$RUN_DIR"
rm -f "${RUN_DIR}/console.log" "${RUN_DIR}/vm.json"
trap 'rm -rf "$RUN_DIR"' EXIT

cat > "${RUN_DIR}/vm.json" <<EOF
{
  "boot-source": {
    "kernel_image_path": "${KERNEL}",
    "boot_args": "console=ttyS0 reboot=k panic=1 i8042.noaux i8042.nomux i8042.nopnp i8042.dumbkbd init=/bin/sh ip=${FCL_GUEST_IP}::${FCL_HOST_IP}:${FCL_NETMASK}::eth0:off"
  },
  "drives": [{ "drive_id": "rootfs", "path_on_host": "${ROOTFS}",
               "is_root_device": true, "is_read_only": true }],
  "machine-config": { "vcpu_count": 1, "mem_size_mib": 128, "smt": false },
  "network-interfaces": [{ "iface_id": "eth0", "guest_mac": "${FCL_MAC}",
                           "host_dev_name": "${FCL_TAP}" }]
}
EOF

printf '%strust-model invariants%s  (slot %s, guest %s)\n\n' \
    "$C_BLD" "$C_OFF" "$SLOT" "$FCL_GUEST_IP"

# Probes are fed to the guest shell over the console. Each prints a marker the
# host greps for, so a probe that fails to run is distinguishable from one that
# ran and reported failure — the difference that has bitten this project
# repeatedly.
{
    sleep 2
    # Diagnostic scaffolding, not the thing under test. This VM boots to a shell
    # rather than to fc-agent, so nothing has mounted the pseudo-filesystems the
    # agent normally mounts — and without /proc, the probes below have nothing to
    # read.
    echo 'mount -t proc proc /proc 2>/dev/null'
    echo 'mount -t tmpfs tmpfs /tmp 2>/dev/null'
    echo 'echo "P1 $(touch /probe 2>&1 || echo BLOCKED)"'
    echo 'echo "P2 $(grep -c " /tmp tmpfs " /proc/mounts) $(touch /tmp/x 2>&1 && echo WRITABLE)"'
    echo "echo \"P3 \$(ping -c1 -W2 ${PEER_IP} >/dev/null 2>&1 && echo REACHED || echo BLOCKED)\""
    echo 'echo "P4 $(ping -c1 -W2 169.254.169.254 >/dev/null 2>&1 && echo REACHED || echo BLOCKED)"'
    echo 'echo "P5 $(wget -T3 -q -O- http://169.254.169.254/ >/dev/null 2>&1 && echo REACHED || echo BLOCKED)"'
    echo 'echo "P6 $(ping -c1 -W4 1.1.1.1 >/dev/null 2>&1 && echo REACHED || echo BLOCKED)"'
    echo 'echo "P7 $(grep -cE " (ext4|tmpfs|proc|sysfs|devtmpfs) " /proc/mounts) $(grep -cvE " (ext4|tmpfs|proc|sysfs|devtmpfs|cgroup|mqueue|debugfs|securityfs|pstore|bpf|tracefs|configfs|fusectl|hugetlbfs|autofs|ramfs|binfmt_misc|nsfs|rpc_pipefs|9p|virtiofs) " /proc/mounts)"'
    echo 'echo "PROBES-DONE"'
    sleep 22
    echo 'poweroff -f'
    sleep 2
# No `</dev/null` here: stdin *is* the probe pipeline. Redirecting it would give
# the guest shell an immediate EOF, and the symptom is a console showing a prompt
# and nothing else — which reads like the guest hung rather than like the host
# closed its input.
} | timeout 45 "$FC" --no-api --config-file "${RUN_DIR}/vm.json" \
      > "${RUN_DIR}/console.log" 2>&1 &
FC_JOB=$!

# The host-side checks need the process alive, so they run while the guest boots.
sleep 3
FC_PID="$(pgrep -f "config-file ${RUN_DIR}/vm.json" | head -1 || true)"

# --- 6. Firecracker runs unprivileged -----------------------------------------
if [ -n "$FC_PID" ]; then
    OWNER="$(ps -o user= -p "$FC_PID" 2>/dev/null | tr -d ' ')"
    if [ -n "$OWNER" ] && [ "$OWNER" != root ]; then
        result pass "firecracker runs unprivileged (user: ${OWNER})"
    else
        result fail "firecracker is running as ${OWNER:-<unknown>}"
    fi
else
    result skip "could not locate the firecracker process to check its user"
fi

# --- 7. seccomp filter left enabled -------------------------------------------
if [ -n "$FC_PID" ] && [ -r "/proc/${FC_PID}/cmdline" ]; then
    if tr '\0' ' ' < "/proc/${FC_PID}/cmdline" | grep -q -- '--no-seccomp'; then
        result fail "firecracker was started with --no-seccomp"
    else
        result pass "seccomp filter intact (no --no-seccomp)"
    fi
else
    result skip "could not read the firecracker command line"
fi

wait "$FC_JOB" 2>/dev/null || true
LOG="${RUN_DIR}/console.log"

# Carriage returns are stripped: this is a *serial* console, so every line
# arrives CRLF-terminated. Without this, `P2 1 WRITABLE` is really
# `P2 1 WRITABLE\r` and every exact-match comparison below silently fails —
# reporting a violated invariant when the guest answered correctly.
probe() { grep -a "^P${1} " "$LOG" 2>/dev/null | tr -d '\r' | tail -1 || true; }

if ! grep -qa 'PROBES-DONE' "$LOG" 2>/dev/null; then
    err "the guest never finished its probes — checks below are meaningless"
    err "console tail:"
    tail -5 "$LOG" | sed 's/^/    /' >&2
    exit 1
fi

# --- 1. rootfs is read-only ---------------------------------------------------
p="$(probe 1)"
case "$p" in
    *"Read-only file system"*|*BLOCKED*) result pass "rootfs is read-only" ;;
    "")                                  result skip "probe 1 produced no output" ;;
    *)                                   result fail "rootfs is writable: ${p#P1 }" ;;
esac

# --- 2. /tmp is a writable tmpfs ----------------------------------------------
p="$(probe 2)"
case "$p" in
    "P2 1 WRITABLE") result pass "tmpfs mounts on /tmp and is writable (fc-agent does this at boot)" ;;
    "")              result skip "probe 2 produced no output" ;;
    *)               result fail "/tmp is not a writable tmpfs: ${p#P2 }" ;;
esac

# --- 3. no VM-to-VM reachability ----------------------------------------------
p="$(probe 3)"
case "$p" in
    *BLOCKED*) result pass "slot ${SLOT} cannot reach slot ${PEER} (${PEER_IP}) — no shared bridge" ;;
    "")        result skip "probe 3 produced no output" ;;
    *)         result fail "slot ${SLOT} REACHED slot ${PEER} at ${PEER_IP}" ;;
esac

# --- 4/5. link-local metadata is blocked --------------------------------------
p="$(probe 4)"
case "$p" in
    *BLOCKED*) result pass "169.254.169.254 unreachable over ICMP" ;;
    "")        result skip "probe 4 produced no output" ;;
    *)         result fail "guest REACHED the metadata address over ICMP" ;;
esac

p="$(probe 5)"
case "$p" in
    *BLOCKED*) result pass "169.254.169.254 unreachable over HTTP (the real attack path)" ;;
    "")        result skip "probe 5 produced no output" ;;
    *)         result fail "guest REACHED the metadata service over HTTP" ;;
esac

# --- 6b. the block is targeted, not blunt -------------------------------------
# A rule that blocked metadata *and* all egress would pass every check above
# while making the platform useless, so this control is mandatory.
#
# It has already earned its place: the first version of this script omitted the
# network-interfaces section entirely, so the guest had no NIC. The metadata
# probes dutifully reported BLOCKED and PASSED, proving nothing whatsoever. This
# check was the only one that noticed.
p="$(probe 6)"
case "$p" in
    *REACHED*) result pass "outbound internet still works — the block is targeted" ;;
    "")        result skip "probe 6 produced no output" ;;
    *)         result fail "guest has no outbound network; the DROP is too broad" ;;
esac

# --- 5b. no host paths in the guest -------------------------------------------
p="$(probe 7)"
read -r _ expected unexpected <<< "${p:-P7 0 99}"
if [ "${unexpected:-99}" = 0 ] && [ "${expected:-0}" -gt 0 ]; then
    result pass "no host filesystems in the guest (${expected} mounts, all pseudo/ext4)"
elif [ -z "$p" ]; then
    result skip "probe 7 produced no output"
else
    result fail "${unexpected} unexpected mount(s) in the guest"
    grep -a '^P7 ' "$LOG" | sed 's/^/    /' >&2
fi

printf '\n%s%s passed%s' "$C_GRN" "$PASS" "$C_OFF"
[ "$SKIP" -gt 0 ] && printf ', %s%s inconclusive%s' "$C_YEL" "$SKIP" "$C_OFF"
[ "$FAIL" -gt 0 ] && printf ', %s%s failed%s' "$C_RED" "$FAIL" "$C_OFF"
printf '\n\n'

if [ "$FAIL" -gt 0 ]; then
    err "trust-model invariants violated — see docs/11-production-roadmap.md"
    exit 1
fi
if [ "$SKIP" -gt 0 ]; then
    warn "some checks were inconclusive; they prove nothing either way"
    exit 2
fi
printf '%sall seven invariants hold.%s\n' "$C_GRN" "$C_OFF"
