#!/usr/bin/env python3
"""Runtime shim for the `python` runtime.

Implements the agent<->handler protocol so a function author only writes
handler.py. Reads one JSON line from stdin, calls handler(event, context),
writes one JSON line to stdout.

Specified in docs/08-runtimes.md.
"""

import json
import sys
import time
import traceback

# Capture the real stdout *before* anything else runs, then point sys.stdout at
# stderr.
#
# stdout is reserved for the protocol. A stray print() in handler code — or in
# any library it imports at module scope — would otherwise land in the middle of
# the JSON stream, and the failure is baffling: the agent reads a corrupt line,
# the invocation fails or hangs, and nothing points at the print. Redirecting
# turns that mistake into a harmless log line, which is why this is the first
# thing the file does.
_protocol_out = sys.stdout
sys.stdout = sys.stderr

_PROTOCOL_VERSION = 1


def _emit(obj):
    _protocol_out.write(json.dumps(obj) + "\n")
    _protocol_out.flush()


class Context:
    """What the handler is told about the invocation it is running."""

    def __init__(self, req):
        ctx = req.get("context", {})
        self.request_id = req.get("id", "")
        self.function_name = ctx.get("function", "unknown")
        self.runtime = ctx.get("runtime", "python")
        self.memory_mib = ctx.get("memory_mib", 0)
        self.deadline_ms = req.get("deadline_ms", 0)
        self._start = time.monotonic()

    def remaining_ms(self):
        """Milliseconds left before the agent gives up on this invocation."""
        elapsed = (time.monotonic() - self._start) * 1000.0
        return max(0, int(self.deadline_ms - elapsed))


def _load_handler():
    """Import handler.py once, at startup.

    Module-level code therefore runs before the first invocation, exactly like
    Lambda: an expensive import or a database pool is paid for once per slot
    rather than once per request.

    A failure here is Init, not Handler — the control plane destroys the slot,
    because a handler that cannot be imported will never work.
    """
    sys.path.insert(0, "/opt")
    import handler as module  # noqa: E402

    fn = getattr(module, "handler", None)
    if not callable(fn):
        raise RuntimeError("handler.py must define a callable named 'handler'")
    return fn


def _reply_for(result, request_id):
    """Normalise a handler's return value into a protocol reply.

    Two shapes are accepted, because both are natural to write:

        return {"message": "hi"}                    -> 200 with that body
        return {"status": 400, "body": {"e": "x"}}  -> explicit status
    """
    if isinstance(result, dict) and "status" in result and "body" in result:
        return {"id": request_id, "status": result["status"], "body": result["body"]}
    return {"id": request_id, "status": 200, "body": result}


def main():
    try:
        handler_fn = _load_handler()
    except Exception:
        # Reported on stderr rather than as a protocol message: there is no
        # invocation id to attach it to yet, and the agent will see the process
        # exit.
        sys.stderr.write("runtime: failed to load handler\n")
        traceback.print_exc(file=sys.stderr)
        sys.exit(1)

    sys.stderr.write("runtime: ready\n")
    sys.stderr.flush()

    while True:
        # readline() rather than `for line in sys.stdin`, whose read-ahead
        # buffering can hold a complete line back until more input arrives —
        # which on a request/response pipe means a deadlock, not a delay.
        line = sys.stdin.readline()
        if not line:
            break  # agent closed the pipe
        line = line.strip()
        if not line:
            continue

        try:
            req = json.loads(line)
        except Exception as e:
            _emit({"id": "", "error": {"type": "Protocol",
                                       "message": "bad request: %s" % e}})
            continue

        request_id = req.get("id", "")
        try:
            result = handler_fn(req.get("payload"), Context(req))
            _emit(_reply_for(result, request_id))
        except Exception as e:
            # The traceback travels back to the caller in the HTTP response, so
            # debugging a handler does not require reading guest console logs.
            _emit({
                "id": request_id,
                "error": {
                    "type": "Handler",
                    "message": "%s: %s" % (type(e).__name__, e),
                    "stack": traceback.format_exc(),
                },
            })


if __name__ == "__main__":
    main()
