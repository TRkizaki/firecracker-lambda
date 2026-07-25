"""Example handler for the `python` runtime.

Everything at module scope runs once per slot, before the first invocation —
exactly like Lambda. This is where an expensive import, a parsed config, or a
database pool belongs, so it is paid for once rather than on every request.

Two things to know:

* ``print()`` is safe here. runtime.py points ``sys.stdout`` at stderr, so it
  becomes a log line instead of corrupting the protocol stream.
* Raising is fine. The shim catches it and returns a ``Handler`` error with the
  traceback attached, which reaches the caller in the HTTP response — so
  debugging does not require reading guest console logs.

Specified in docs/08-runtimes.md.
"""

import sys

# Runs once per slot, not once per invocation.
print("handler.py: module loaded", file=sys.stderr)


def handler(event, context):
    """Return a JSON-serialisable value.

    ``event`` is the invocation payload. ``context`` carries ``request_id``,
    ``function_name``, ``memory_mib``, ``deadline_ms`` and ``remaining_ms()``.
    """
    event = event or {}
    name = event.get("name", "world")

    if not isinstance(name, str) or not name:
        # Returning an explicit envelope sets the status code. Anything else is
        # returned as the body with 200.
        return {"status": 400, "body": {"error": "name must be a non-empty string"}}

    return {"message": f"hello {name}"}
