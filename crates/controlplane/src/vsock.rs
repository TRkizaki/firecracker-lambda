//! Host side of the vsock channel to a guest agent.
//!
//! Firecracker exposes vsock as a Unix socket with a text handshake, so the host
//! never touches `AF_VSOCK` directly:
//!
//! * **Host → guest**: connect to `uds_path`, send `CONNECT <port>\n`, read
//!   `OK <assigned_port>\n`, and from then on the socket is a byte stream to the
//!   guest listener.
//! * **Guest → host**: the guest's connection arrives on `<uds_path>_<port>`,
//!   which the host must already be listening on.
//!
//! Specified in docs/07-agent-protocol.md.

use std::path::{Path, PathBuf};
use std::time::Duration;

use fcl_proto::{Message, MAX_MESSAGE_BYTES, PORT_INVOKE, PORT_READY};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::{UnixListener, UnixStream};

#[derive(Debug, thiserror::Error)]
pub enum VsockError {
    #[error("io: {0}")]
    Io(#[from] std::io::Error),
    #[error("timed out after {0:?}")]
    Timeout(Duration),
    /// Firecracker closes the connection instead of replying `OK` when nothing
    /// is listening on the guest port — which during startup is normal, not an
    /// error, and is why slot creation retries rather than failing.
    #[error("guest is not listening on port {0}")]
    NotListening(u32),
    #[error("unexpected handshake reply: {0:?}")]
    BadHandshake(String),
    #[error("message exceeds {MAX_MESSAGE_BYTES} bytes")]
    TooLarge,
    #[error("guest closed the connection")]
    Closed,
    #[error("malformed message: {0}")]
    Malformed(String),
}

pub type Result<T> = std::result::Result<T, VsockError>;

/// A connection to the guest agent, after a completed handshake.
pub struct AgentConn {
    reader: BufReader<UnixStream>,
}

impl AgentConn {
    /// Connect to the guest and complete Firecracker's `CONNECT` handshake.
    pub async fn connect(uds_path: impl AsRef<Path>, port: u32) -> Result<Self> {
        let mut stream = UnixStream::connect(uds_path.as_ref()).await?;
        stream.write_all(format!("CONNECT {port}\n").as_bytes()).await?;
        stream.flush().await?;

        let mut reader = BufReader::new(stream);
        let mut line = String::new();
        let n = reader.read_line(&mut line).await?;

        // A clean EOF here means Firecracker accepted our connection but found
        // nothing listening on the guest side.
        if n == 0 {
            return Err(VsockError::NotListening(port));
        }
        if !line.starts_with("OK ") {
            return Err(VsockError::BadHandshake(line.trim_end().to_string()));
        }
        // The port Firecracker reports is its own bookkeeping; it is not used.
        Ok(Self { reader })
    }

    pub async fn connect_invoke(uds_path: impl AsRef<Path>) -> Result<Self> {
        Self::connect(uds_path, PORT_INVOKE).await
    }

    /// Send one message and read one reply.
    ///
    /// Strictly sequential, matching the agent: no pipelining, no interleaving.
    pub async fn request(&mut self, msg: &Message, timeout: Duration) -> Result<Message> {
        let line = serde_json::to_string(msg).map_err(|e| VsockError::Malformed(e.to_string()))?;
        if line.len() > MAX_MESSAGE_BYTES {
            return Err(VsockError::TooLarge);
        }

        self.reader.get_mut().write_all(line.as_bytes()).await?;
        self.reader.get_mut().write_all(b"\n").await?;
        self.reader.get_mut().flush().await?;

        let mut reply = String::new();
        let read = tokio::time::timeout(timeout, self.reader.read_line(&mut reply))
            .await
            .map_err(|_| VsockError::Timeout(timeout))??;
        if read == 0 {
            return Err(VsockError::Closed);
        }
        if reply.len() > MAX_MESSAGE_BYTES {
            return Err(VsockError::TooLarge);
        }
        serde_json::from_str(reply.trim()).map_err(|e| VsockError::Malformed(e.to_string()))
    }
}

/// Listens for the guest's one-shot readiness announcement.
///
/// Created **before** the VM starts. A guest that reaches userspace in ~100 ms
/// will otherwise connect before the host is listening, and Firecracker refuses
/// the connection — which surfaces much later as a boot timeout with a perfectly
/// healthy guest.
pub struct ReadyListener {
    listener: UnixListener,
    path: PathBuf,
}

impl ReadyListener {
    pub fn bind(uds_path: impl AsRef<Path>) -> Result<Self> {
        let path = ready_socket_path(uds_path.as_ref());
        // A leftover socket from a killed process makes bind fail with
        // AddrInUse; nothing else should ever own this path.
        let _ = std::fs::remove_file(&path);
        let listener = UnixListener::bind(&path)?;
        Ok(Self { listener, path })
    }

    /// Wait for the agent's `ready` message.
    pub async fn wait(&self, timeout: Duration) -> Result<Message> {
        let accepted = tokio::time::timeout(timeout, self.listener.accept())
            .await
            .map_err(|_| VsockError::Timeout(timeout))?;
        let (stream, _) = accepted?;

        let mut reader = BufReader::new(stream);
        let mut line = String::new();
        let n = tokio::time::timeout(timeout, reader.read_line(&mut line))
            .await
            .map_err(|_| VsockError::Timeout(timeout))??;
        if n == 0 {
            return Err(VsockError::Closed);
        }
        serde_json::from_str(line.trim()).map_err(|e| VsockError::Malformed(e.to_string()))
    }
}

impl Drop for ReadyListener {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.path);
    }
}

/// Where a guest-initiated connection to `port` arrives on the host.
pub fn guest_socket_path(uds_path: &Path, port: u32) -> PathBuf {
    // Note the underscore: Firecracker appends `_<port>` to the *filename*, not
    // a path component. `uds_path/51` would be a directory that never exists.
    let mut s = uds_path.as_os_str().to_os_string();
    s.push(format!("_{port}"));
    PathBuf::from(s)
}

pub fn ready_socket_path(uds_path: &Path) -> PathBuf {
    guest_socket_path(uds_path, PORT_READY)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn guest_socket_appends_underscore_port_to_the_filename() {
        let p = guest_socket_path(Path::new("/run/slot0/v.sock"), 51);
        assert_eq!(p, PathBuf::from("/run/slot0/v.sock_51"));
        // Emphatically not a path component: this is the mistake that produces
        // "connection refused" against a socket that looks correct.
        assert_ne!(p, PathBuf::from("/run/slot0/v.sock/51"));
    }

    #[test]
    fn ready_path_uses_port_51() {
        assert_eq!(
            ready_socket_path(Path::new("/run/slot7/v.sock")),
            PathBuf::from("/run/slot7/v.sock_51")
        );
    }
}
