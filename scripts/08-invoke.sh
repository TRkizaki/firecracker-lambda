#!/usr/bin/env bash
#
# Send one invocation to a slot over vsock.
#
#   08-invoke.sh <slot> [payload-json] [--deadline-ms N] [--ping] [--raw]
#
# Needs no sudo. This is the reference implementation of the host side of
# docs/07-agent-protocol.md — deliberately plain, so the protocol can be checked
# by reading a shell script rather than a Rust client.
#
# Firecracker maps a host-initiated vsock connection through a text handshake on
# the backing Unix socket:
#
#     ->  CONNECT 52\n
#     <-  OK <assigned_host_port>\n
#     ... then the socket is a byte stream to the guest listener
#
# The port in the OK line is Firecracker's own bookkeeping and is ignored.

set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

load_profile

SLOT=""
PAYLOAD=""
DEADLINE=3000
MODE=invoke
RAW=0

while [ $# -gt 0 ]; do
    case "$1" in
        --deadline-ms) shift; DEADLINE="${1:-3000}" ;;
        --deadline-ms=*) DEADLINE="${1#*=}" ;;
        --ping) MODE=ping ;;
        --raw)  RAW=1 ;;
        -*) die "unknown option: $1" ;;
        *)  if [ -z "$SLOT" ]; then SLOT="$1"; else PAYLOAD="$1"; fi ;;
    esac
    shift
done

[ -n "$SLOT" ] || die "usage: $(basename "$0") <slot> ['{\"json\":\"payload\"}'] [--deadline-ms N] [--ping]"
PAYLOAD="${PAYLOAD:-{\}}"

fcl_slot_net "$SLOT"
VSOCK="${FCL_ROOT}/run/slot${SLOT}/v.sock"

[ -S "$VSOCK" ] || die "no vsock at run/slot${SLOT}/v.sock — is the slot running? (make run SLOT=${SLOT})"
command -v socat >/dev/null 2>&1 || die "socat is required — run 'make deps'"

# Correlates the request with the reply and with the agent's logs. Uses the
# nanosecond clock plus the pid rather than a random source, so it stays unique
# without depending on anything being installed.
ID="cli-$(date +%s%N)-$$"

if [ "$MODE" = ping ]; then
    REQUEST="$(printf '{"type":"ping","v":1,"id":"%s"}' "$ID")"
else
    # Validated here rather than being discovered as a protocol error inside the
    # guest, where the only evidence would be a line in the console log.
    printf '%s' "$PAYLOAD" | jq -e . >/dev/null 2>&1 \
        || die "payload is not valid JSON: ${PAYLOAD}"
    REQUEST="$(jq -cn --arg id "$ID" --argjson dl "$DEADLINE" --argjson p "$PAYLOAD" \
        '{type:"invoke", v:1, id:$id, deadline_ms:$dl, payload:$p}')"
fi

# Getting socat to behave here takes more care than it looks, and the reasons are
# worth recording because the failure modes are silent:
#
#   * Plain `socat - UNIX-CONNECT:…` closes both directions when stdin hits EOF,
#     which happens immediately after the request is written. The reply is then
#     lost and the output contains only Firecracker's "OK <port>" line — an empty
#     response with no error anywhere. `-t` does not prevent this.
#   * `shut-none` keeps the connection open and the reply arrives, but socat then
#     lingers for the whole `-t` window regardless, because the agent holds the
#     connection open for further requests and never closes its end.
#   * `-t` cannot simply be made small: it has to be at least the deadline, or a
#     slow but perfectly valid response is cut off.
#
# So socat runs in the background and is stopped as soon as a reply appears. That
# is fast in the common case and still bounded by the deadline.
WAIT_S=$(( (DEADLINE + 999) / 1000 + 1 ))
TMP="$(mktemp)"
trap 'rm -f "$TMP"' EXIT

# No `sleep` holding stdin open: `shut-none` is what keeps the connection alive
# after EOF, so the writer can exit immediately. An earlier version slept here,
# which made every invocation cost the full window — and worse, `wait` on a
# backgrounded *pipeline* blocks until every member finishes, so killing socat
# did not help while the sleeping writer was still a member of the job.
{
    printf 'CONNECT %s\n' "$FCL_PORT_INVOKE"
    printf '%s\n' "$REQUEST"
} | socat -t"$WAIT_S" - "UNIX-CONNECT:${VSOCK},shut-none" > "$TMP" 2>/dev/null &
SOCAT_JOB=$!

# Poll for a protocol line rather than waiting out the window. 20 ms is far below
# human perception and far above the cost of a stat().
for _ in $(seq 1 $(( WAIT_S * 50 ))); do
    grep -q '"type"' "$TMP" 2>/dev/null && break
    kill -0 "$SOCAT_JOB" 2>/dev/null || break
    sleep 0.02
done

# Deliberately not `wait`ed: the response is already on disk, and waiting on a
# pipeline job means waiting for members that have nothing left to say.
kill "$SOCAT_JOB" 2>/dev/null || true
RESPONSE="$(cat "$TMP")"

if [ "$RAW" -eq 1 ]; then
    printf '%s\n' "$RESPONSE"
    exit 0
fi

# Firecracker's "OK <port>" handshake reply is not part of our protocol, so it is
# stripped before anything tries to parse the rest as JSON.
BODY="$(printf '%s\n' "$RESPONSE" | grep -v '^OK [0-9]*$' || true)"

if [ -z "${BODY//[[:space:]]/}" ]; then
    err "no response from slot ${SLOT}"
    err ""
    err "the connection was accepted but nothing came back. usual causes:"
    err "  - the image has no agent yet (check artifacts/*.meta for FCL_IMG_HAS_AGENT)"
    err "  - the handler wrote a reply but did not flush it"
    err "  - the handler exceeded --deadline-ms ${DEADLINE}"
    err "console log: run/slot${SLOT}/console.log"
    exit 1
fi

printf '%s\n' "$BODY" | jq .

# Exit non-zero on a protocol-level error so this is usable in a pipeline.
if printf '%s' "$BODY" | jq -e '.type == "error"' >/dev/null 2>&1; then
    exit 1
fi
