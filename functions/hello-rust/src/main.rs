//! Example handler for the `rust-static` runtime.
//!
//! The contract is deliberately minimal: read one JSON line from stdin, write
//! one JSON line to stdout, repeat. Nothing here depends on this project's
//! crates — a handler is just a program that speaks the protocol, which is why a
//! Go, C or Zig binary works identically.
//!
//! Two rules that are easy to get wrong:
//!
//! * **stdout is reserved for the protocol.** Log to stderr; the agent forwards
//!   it to the host with the invocation id attached. A stray `println!` corrupts
//!   the stream and the invocation hangs until its deadline.
//! * **Flush after every reply.** Without it the response sits in a buffer, the
//!   agent waits, and the invocation times out with nothing in any log to say
//!   why. This is the classic first bug.
//!
//! Specified in docs/08-runtimes.md.

use std::io::{self, BufRead, Write};

use serde_json::{json, Value};

/// The function itself. Everything else in this file is protocol plumbing.
fn handler(payload: &Value) -> Result<Value, String> {
    let name = payload.get("name").and_then(Value::as_str).unwrap_or("world");
    if name.is_empty() {
        return Err("name must not be empty".into());
    }
    Ok(json!({ "message": format!("hello {name}") }))
}

fn main() -> io::Result<()> {
    // Anything expensive belongs here, before the loop. It runs once per slot,
    // not once per invocation — that is the execution-context reuse the platform
    // is built around.
    eprintln!("hello-rust: ready");

    let stdin = io::stdin();
    let mut stdout = io::stdout();

    for line in stdin.lock().lines() {
        let line = line?;
        if line.trim().is_empty() {
            continue;
        }

        // A malformed request is the agent's bug, not ours, but replying with a
        // structured error beats crashing: the agent can then report something
        // useful instead of "handler exited".
        let req: Value = match serde_json::from_str(&line) {
            Ok(v) => v,
            Err(e) => {
                let out = json!({
                    "id": "",
                    "error": { "type": "Protocol", "message": format!("bad request: {e}") }
                });
                writeln!(stdout, "{out}")?;
                stdout.flush()?;
                continue;
            }
        };

        let id = req.get("id").and_then(Value::as_str).unwrap_or_default().to_string();
        let payload = req.get("payload").cloned().unwrap_or(Value::Null);

        let out = match handler(&payload) {
            Ok(body) => json!({ "id": id, "status": 200, "body": body }),
            Err(message) => json!({
                "id": id,
                "error": { "type": "Handler", "message": message }
            }),
        };

        writeln!(stdout, "{out}")?;
        stdout.flush()?; // required — see the module comment
    }

    Ok(())
}
