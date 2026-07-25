//! Wire protocol shared by the guest agent and the control plane.
//!
//! Two protocols live here, deliberately using the same framing:
//!
//! * [`Message`] — host ↔ guest, over vsock.
//! * [`HandlerRequest`] / [`HandlerReply`] — agent ↔ handler, over stdin/stdout.
//!
//! The agent is essentially a proxy between the two, which is why a new runtime
//! needs no change to the agent or the control plane: it only has to read JSON
//! lines from stdin and write them to stdout.
//!
//! Specified in docs/07-agent-protocol.md and docs/08-runtimes.md.

use serde::{Deserialize, Serialize};
use serde_json::Value;

/// Protocol version carried by every [`Message`]. A receiver seeing an unknown
/// version answers with a [`ErrorType::Protocol`] error rather than guessing.
pub const PROTOCOL_VERSION: u8 = 1;

/// Reserved by the vsock specification; the host is always CID 2.
pub const HOST_CID: u32 = 2;

/// Guest → host: readiness announcement, once per boot.
pub const PORT_READY: u32 = 51;

/// Host → guest: invocations and health checks.
pub const PORT_INVOKE: u32 = 52;

/// Longest accepted line. An unbounded read on a channel fed by untrusted code
/// is a denial-of-service primitive, so the receiver closes the connection
/// rather than growing a buffer without limit.
pub const MAX_MESSAGE_BYTES: usize = 1024 * 1024;

/// Why an invocation failed — and, operationally more important, whether the
/// slot can be reused afterwards.
///
/// [`ErrorType::Handler`] is the *only* reusable failure: the handler ran and
/// raised, which is an application-level event that leaves the slot in a defined
/// state. Everything else destroys the slot, because its state is unknown, and a
/// corrupted slot silently returned to the pool is far worse than a wasted boot.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum ErrorType {
    /// The handler could not be loaded or started. Destroy — it will never work.
    Init,
    /// The handler ran and raised. **Reuse.**
    Handler,
    /// `deadline_ms` elapsed. Destroy: the handler's state is unknown.
    Timeout,
    /// Agent-internal failure. Destroy.
    Runtime,
    /// Malformed or unsupported message. Destroy.
    Protocol,
}

impl ErrorType {
    /// Whether a slot that produced this error may be returned to the pool.
    pub fn slot_is_reusable(self) -> bool {
        matches!(self, ErrorType::Handler)
    }
}

/// A message on the vsock channel. JSON Lines: one object per line, `\n`
/// terminated, no embedded literal newlines.
///
/// Unknown fields are ignored rather than rejected, so a newer control plane can
/// add fields without breaking an older agent.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "lowercase")]
pub enum Message {
    /// Guest → host on [`PORT_READY`], once, as soon as invocations can be served.
    Ready {
        v: u8,
        runtime: String,
        agent_version: String,
        /// Milliseconds from kernel start to ready, measured *inside* the guest,
        /// so it excludes Firecracker startup and host-side setup. The control
        /// plane measures wall-clock separately; the difference is the
        /// platform's own overhead.
        boot_ms: u64,
    },

    /// Host → guest on [`PORT_INVOKE`].
    Invoke {
        v: u8,
        id: String,
        /// Wall-clock budget. Enforced on both sides — the agent so the handler
        /// is stopped and the slot stays reusable, the host as a backstop for a
        /// guest too wedged to report anything.
        deadline_ms: u64,
        payload: Value,
    },

    /// Guest → host: a successful invocation.
    Response {
        v: u8,
        id: String,
        status: u16,
        body: Value,
        /// Handler execution time, excluding protocol overhead.
        duration_ms: u64,
    },

    /// Guest → host: a failed invocation.
    Error {
        v: u8,
        id: String,
        #[serde(rename = "errorType")]
        error_type: ErrorType,
        #[serde(rename = "errorMessage")]
        error_message: String,
        #[serde(skip_serializing_if = "Option::is_none", default)]
        stack: Option<String>,
    },

    /// Host → guest: liveness check for a pooled slot.
    Ping { v: u8, id: String },

    /// Guest → host: reply to [`Message::Ping`].
    Pong { v: u8, id: String },
}

impl Message {
    pub fn ready(runtime: impl Into<String>, boot_ms: u64) -> Self {
        Message::Ready {
            v: PROTOCOL_VERSION,
            runtime: runtime.into(),
            agent_version: env!("CARGO_PKG_VERSION").to_string(),
            boot_ms,
        }
    }

    pub fn response(id: impl Into<String>, status: u16, body: Value, duration_ms: u64) -> Self {
        Message::Response { v: PROTOCOL_VERSION, id: id.into(), status, body, duration_ms }
    }

    pub fn error(id: impl Into<String>, error_type: ErrorType, msg: impl Into<String>) -> Self {
        Message::Error {
            v: PROTOCOL_VERSION,
            id: id.into(),
            error_type,
            error_message: msg.into(),
            stack: None,
        }
    }

    pub fn with_stack(mut self, s: Option<String>) -> Self {
        if let Message::Error { ref mut stack, .. } = self {
            *stack = s;
        }
        self
    }

    /// The version this message declares, for the compatibility check.
    pub fn version(&self) -> u8 {
        match *self {
            Message::Ready { v, .. }
            | Message::Invoke { v, .. }
            | Message::Response { v, .. }
            | Message::Error { v, .. }
            | Message::Ping { v, .. }
            | Message::Pong { v, .. } => v,
        }
    }
}

// ---------------------------------------------------------------- handler ----

/// What the handler is told about the invocation it is running.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HandlerContext {
    pub function: String,
    pub runtime: String,
    pub memory_mib: u64,
}

/// Agent → handler, one JSON line on the handler's stdin.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HandlerRequest {
    pub id: String,
    pub deadline_ms: u64,
    pub payload: Value,
    pub context: HandlerContext,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HandlerError {
    #[serde(rename = "type", default = "default_error_type")]
    pub kind: ErrorType,
    pub message: String,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub stack: Option<String>,
}

fn default_error_type() -> ErrorType {
    ErrorType::Handler
}

/// Handler → agent, one JSON line on the handler's stdout.
///
/// Modelled with optional fields rather than an enum so that a handler written
/// by hand, in any language, is easy to get right: emit `status`/`body` for
/// success or `error` for failure.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HandlerReply {
    pub id: String,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub status: Option<u16>,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub body: Option<Value>,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub error: Option<HandlerError>,
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn ready_matches_the_documented_shape() {
        let m = Message::ready("rust-static", 118);
        let v: Value = serde_json::from_str(&serde_json::to_string(&m).unwrap()).unwrap();
        assert_eq!(v["type"], "ready");
        assert_eq!(v["v"], 1);
        assert_eq!(v["runtime"], "rust-static");
        assert_eq!(v["boot_ms"], 118);
    }

    #[test]
    fn error_uses_camel_case_field_names() {
        // docs/07-agent-protocol.md specifies errorType and errorMessage.
        let m = Message::error("id-1", ErrorType::Handler, "boom");
        let s = serde_json::to_string(&m).unwrap();
        assert!(s.contains("\"errorType\":\"Handler\""), "got {s}");
        assert!(s.contains("\"errorMessage\":\"boom\""), "got {s}");
        // stack is omitted rather than serialised as null
        assert!(!s.contains("stack"), "got {s}");
    }

    #[test]
    fn invoke_round_trips() {
        let line = r#"{"type":"invoke","v":1,"id":"demo-1","deadline_ms":3000,"payload":{"name":"world"}}"#;
        let m: Message = serde_json::from_str(line).unwrap();
        match m {
            Message::Invoke { id, deadline_ms, payload, .. } => {
                assert_eq!(id, "demo-1");
                assert_eq!(deadline_ms, 3000);
                assert_eq!(payload["name"], "world");
            }
            other => panic!("wrong variant: {other:?}"),
        }
    }

    #[test]
    fn unknown_fields_are_ignored_not_rejected() {
        // A newer control plane must be able to add fields without breaking an
        // older agent.
        let line = r#"{"type":"ping","v":1,"id":"hc-1","trace_id":"abc","future":42}"#;
        assert!(serde_json::from_str::<Message>(line).is_ok());
    }

    #[test]
    fn only_handler_errors_keep_the_slot() {
        assert!(ErrorType::Handler.slot_is_reusable());
        for e in [ErrorType::Init, ErrorType::Timeout, ErrorType::Runtime, ErrorType::Protocol] {
            assert!(!e.slot_is_reusable(), "{e:?} must destroy the slot");
        }
    }

    #[test]
    fn handler_reply_accepts_both_shapes() {
        let ok: HandlerReply =
            serde_json::from_str(r#"{"id":"a","status":200,"body":{"x":1}}"#).unwrap();
        assert_eq!(ok.status, Some(200));
        assert!(ok.error.is_none());

        let err: HandlerReply =
            serde_json::from_str(r#"{"id":"a","error":{"message":"bad input"}}"#).unwrap();
        // type defaults to Handler, the reusable case, when a handler omits it.
        assert_eq!(err.error.as_ref().unwrap().kind, ErrorType::Handler);
        assert_eq!(err.error.unwrap().message, "bad input");
    }

    #[test]
    fn a_response_body_never_contains_a_raw_newline() {
        // JSON Lines framing depends on this: serde_json escapes newlines inside
        // strings, so a handler returning multi-line text cannot corrupt framing.
        let m = Message::response("id", 200, json!({"text": "one\ntwo"}), 1);
        let s = serde_json::to_string(&m).unwrap();
        assert!(!s.contains('\n'), "serialised message must be a single line");
        assert!(s.contains("\\n"));
    }
}
