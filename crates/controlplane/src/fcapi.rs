//! A minimal HTTP/1.1 client for the Firecracker REST API over a Unix socket.
//!
//! [09 — Language decision](../../../docs/09-language-decision.md) records that
//! this project hand-rolls the Firecracker client rather than depending on a
//! community crate. The surface is small enough to justify going one step
//! further and not using an HTTP library either:
//!
//! * every request is `PUT`, `PATCH` or `GET` on a fixed path,
//! * every body is a small JSON document we produce,
//! * every response is `204 No Content` or a small JSON document,
//! * both ends of the socket belong to us, so there is no hostile input.
//!
//! What that removes is not just dependencies but *uncertainty*: no chunked
//! transfer decoding, no keep-alive edge cases, no version churn across
//! hyper/hyperlocal releases. A connection per request costs microseconds on a
//! Unix socket and is used at most a dozen times per slot.
//!
//! Responses from Firecracker always carry `Content-Length`; chunked encoding is
//! detected and rejected loudly rather than mis-parsed.

use std::path::{Path, PathBuf};
use std::time::Duration;

use serde_json::Value;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::UnixStream;

#[derive(Debug, thiserror::Error)]
pub enum ApiError {
    #[error("connecting to {path}: {source}")]
    Connect { path: PathBuf, source: std::io::Error },
    #[error("io: {0}")]
    Io(#[from] std::io::Error),
    #[error("timed out after {0:?}")]
    Timeout(Duration),
    #[error("malformed response: {0}")]
    Malformed(String),
    /// Firecracker answered, and said no. `fault_message` is its own wording,
    /// which is usually precise about which field it disliked.
    #[error("firecracker returned {status}: {fault_message}")]
    Status { status: u16, fault_message: String },
}

pub type Result<T> = std::result::Result<T, ApiError>;

/// A client bound to one microVM's API socket.
#[derive(Debug, Clone)]
pub struct FcApi {
    socket: PathBuf,
    timeout: Duration,
}

impl FcApi {
    pub fn new(socket: impl Into<PathBuf>) -> Self {
        Self { socket: socket.into(), timeout: Duration::from_secs(10) }
    }

    pub fn with_timeout(mut self, t: Duration) -> Self {
        self.timeout = t;
        self
    }

    pub fn socket_path(&self) -> &Path {
        &self.socket
    }

    pub async fn put(&self, path: &str, body: &Value) -> Result<Option<Value>> {
        self.request("PUT", path, Some(body)).await
    }

    pub async fn patch(&self, path: &str, body: &Value) -> Result<Option<Value>> {
        self.request("PATCH", path, Some(body)).await
    }

    pub async fn get(&self, path: &str) -> Result<Option<Value>> {
        self.request("GET", path, None).await
    }

    /// `PUT /actions` with the given action type.
    pub async fn action(&self, action: &str) -> Result<()> {
        self.put("/actions", &serde_json::json!({ "action_type": action })).await?;
        Ok(())
    }

    /// Wait for the API socket to appear and answer.
    ///
    /// Firecracker creates its socket a few milliseconds after exec, so the
    /// first connection attempt usually loses the race. Polling here keeps that
    /// detail out of every call site.
    pub async fn wait_ready(&self, within: Duration) -> Result<()> {
        let deadline = tokio::time::Instant::now() + within;
        let mut delay = Duration::from_millis(1);
        loop {
            if self.get("/").await.is_ok() {
                return Ok(());
            }
            if tokio::time::Instant::now() >= deadline {
                return Err(ApiError::Timeout(within));
            }
            tokio::time::sleep(delay).await;
            // Backoff, capped: a slot that is going to answer does so in a few
            // milliseconds, and one that is not should not be polled hard.
            delay = (delay * 2).min(Duration::from_millis(25));
        }
    }

    async fn request(&self, method: &str, path: &str, body: Option<&Value>) -> Result<Option<Value>> {
        let fut = self.request_inner(method, path, body);
        match tokio::time::timeout(self.timeout, fut).await {
            Ok(r) => r,
            Err(_) => Err(ApiError::Timeout(self.timeout)),
        }
    }

    async fn request_inner(
        &self,
        method: &str,
        path: &str,
        body: Option<&Value>,
    ) -> Result<Option<Value>> {
        let mut stream = UnixStream::connect(&self.socket)
            .await
            .map_err(|source| ApiError::Connect { path: self.socket.clone(), source })?;

        let payload = body.map(|b| serde_json::to_vec(b).unwrap_or_default());
        let mut req = format!(
            "{method} {path} HTTP/1.1\r\nHost: localhost\r\nAccept: application/json\r\n"
        );
        match &payload {
            Some(p) => req.push_str(&format!(
                "Content-Type: application/json\r\nContent-Length: {}\r\n\r\n",
                p.len()
            )),
            None => req.push_str("\r\n"),
        }

        stream.write_all(req.as_bytes()).await?;
        if let Some(p) = &payload {
            stream.write_all(p).await?;
        }
        stream.flush().await?;

        read_response(&mut stream).await
    }
}

/// Read exactly one HTTP response, framed by `Content-Length`.
///
/// An earlier version sent `Connection: close` and used `read_to_end`, on the
/// assumption that the server would close the socket. **Firecracker does not.**
/// It answers correctly — the request appears in its log with `200 OK` — and
/// then holds the connection open, so `read_to_end` blocks until the client's
/// own timeout expires. The visible symptom was every slot failing to boot with
/// "timed out after 5s" while Firecracker's log showed the request succeeding:
/// a client bug that looks exactly like a server failure.
///
/// So the response is framed properly: headers first, then exactly
/// `Content-Length` bytes. EOF is still honoured for servers that do close.
async fn read_response(stream: &mut UnixStream) -> Result<Option<Value>> {
    let mut buf = Vec::with_capacity(1024);
    let mut chunk = [0u8; 1024];

    // Headers.
    let head_end = loop {
        if let Some(p) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
            break p;
        }
        let n = stream.read(&mut chunk).await?;
        if n == 0 {
            return Err(ApiError::Malformed("connection closed before headers".into()));
        }
        buf.extend_from_slice(&chunk[..n]);
        if buf.len() > 64 * 1024 {
            return Err(ApiError::Malformed("headers exceed 64 KiB".into()));
        }
    };

    let head = std::str::from_utf8(&buf[..head_end])
        .map_err(|_| ApiError::Malformed("headers are not utf-8".into()))?
        .to_string();

    let content_length = head
        .lines()
        .find_map(|l| {
            let (k, v) = l.split_once(':')?;
            k.trim().eq_ignore_ascii_case("content-length").then(|| v.trim().parse::<usize>().ok())?
        })
        .unwrap_or(0);

    // Body.
    let want = head_end + 4 + content_length;
    while buf.len() < want {
        let n = stream.read(&mut chunk).await?;
        if n == 0 {
            break; // server closed early; parse_response reports what arrived
        }
        buf.extend_from_slice(&chunk[..n]);
    }

    parse_response(&buf)
}

/// Split an HTTP/1.1 response into status and JSON body.
fn parse_response(raw: &[u8]) -> Result<Option<Value>> {
    let split = raw
        .windows(4)
        .position(|w| w == b"\r\n\r\n")
        .ok_or_else(|| ApiError::Malformed("no header terminator".into()))?;
    let head = std::str::from_utf8(&raw[..split])
        .map_err(|_| ApiError::Malformed("headers are not utf-8".into()))?;
    let body = &raw[split + 4..];

    let mut lines = head.split("\r\n");
    let status_line = lines.next().unwrap_or_default();
    let status: u16 = status_line
        .split_whitespace()
        .nth(1)
        .and_then(|s| s.parse().ok())
        .ok_or_else(|| ApiError::Malformed(format!("bad status line: {status_line:?}")))?;

    // Firecracker always sends Content-Length. Chunked would silently mis-parse,
    // so it is rejected explicitly rather than left to produce garbage.
    if head.to_ascii_lowercase().contains("transfer-encoding: chunked") {
        return Err(ApiError::Malformed("chunked encoding is not supported".into()));
    }

    let json = if body.is_empty() {
        None
    } else {
        serde_json::from_slice::<Value>(body).ok()
    };

    if (200..300).contains(&status) {
        return Ok(json);
    }

    // Firecracker reports errors as {"fault_message": "..."}, which names the
    // offending field far better than a bare status code would.
    let fault = json
        .as_ref()
        .and_then(|v| v.get("fault_message"))
        .and_then(Value::as_str)
        .map(str::to_owned)
        .unwrap_or_else(|| String::from_utf8_lossy(body).trim().to_string());
    Err(ApiError::Status { status, fault_message: fault })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_204_with_no_body() {
        let raw = b"HTTP/1.1 204 No Content\r\nServer: Firecracker API\r\n\r\n";
        assert_eq!(parse_response(raw).unwrap(), None);
    }

    #[test]
    fn parses_200_with_json() {
        let raw = b"HTTP/1.1 200 OK\r\nContent-Length: 24\r\n\r\n{\"state\":\"Running\",\"a\":1}";
        let v = parse_response(raw).unwrap().unwrap();
        assert_eq!(v["state"], "Running");
    }

    #[test]
    fn surfaces_firecrackers_own_fault_message() {
        // The useful part of a 400 is which field it disliked, not the number.
        let body = r#"{"fault_message":"Invalid boot source: kernel not found"}"#;
        let raw = format!(
            "HTTP/1.1 400 Bad Request\r\nContent-Length: {}\r\n\r\n{body}",
            body.len()
        );
        match parse_response(raw.as_bytes()) {
            Err(ApiError::Status { status, fault_message }) => {
                assert_eq!(status, 400);
                assert!(fault_message.contains("kernel not found"), "{fault_message}");
            }
            other => panic!("expected a Status error, got {other:?}"),
        }
    }

    #[test]
    fn rejects_chunked_rather_than_misparsing_it() {
        let raw = b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n";
        assert!(matches!(parse_response(raw), Err(ApiError::Malformed(_))));
    }

    #[test]
    fn rejects_a_truncated_response() {
        assert!(matches!(parse_response(b"HTTP/1.1 200 OK\r\n"), Err(ApiError::Malformed(_))));
    }
}
