//! One microVM: spawn, configure, boot, invoke, tear down.
//!
//! The failure mode this module exists to prevent is a **leaked slot** — an
//! error path that returns without destroying the VM. At one percent of
//! requests that is a host out of memory overnight, so every path either
//! returns the slot or destroys it, and there is no third option.
//!
//! Teardown is idempotent and runs from `Drop` as a backstop, so a panic or an
//! early `?` cannot strand a Firecracker process.
//!
//! Specified in docs/10-control-plane.md.

use std::path::PathBuf;
use std::process::Stdio;
use std::time::{Duration, Instant};

use fcl_proto::{ErrorType, Message, PROTOCOL_VERSION};
use serde_json::{json, Value};
use tokio::process::{Child, Command};
use tracing::{debug, warn};

use crate::fcapi::FcApi;
use crate::vsock::{AgentConn, ReadyListener, VsockError};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SlotState {
    Booting,
    Ready,
    Busy,
    Draining,
    Dead,
}

#[derive(Debug, thiserror::Error)]
pub enum SlotError {
    #[error("spawning firecracker: {0}")]
    Spawn(#[source] std::io::Error),
    #[error("firecracker exited during boot: {0}")]
    ExitedDuringBoot(String),
    #[error("api: {0}")]
    Api(#[from] crate::fcapi::ApiError),
    #[error("vsock: {0}")]
    Vsock(#[from] crate::vsock::VsockError),
    #[error("boot timed out after {0:?}")]
    BootTimeout(Duration),
    #[error("io: {0}")]
    Io(#[from] std::io::Error),
    #[error("{0}")]
    Other(String),
}

/// Everything a slot needs, resolved before anything is spawned.
#[derive(Debug, Clone)]
pub struct SlotConfig {
    pub index: u32,
    pub firecracker_bin: PathBuf,
    pub kernel: PathBuf,
    pub rootfs: PathBuf,
    pub run_dir: PathBuf,
    pub tap: String,
    pub guest_ip: String,
    pub host_ip: String,
    pub netmask: String,
    pub guest_mac: String,
    pub init: String,
    pub vcpus: u32,
    pub mem_mib: u32,
    pub arch: String,
    pub boot_timeout: Duration,
}

impl SlotConfig {
    /// Build the kernel command line.
    ///
    /// Deliberately absent: `root=` and `pci=off`. Firecracker appends both
    /// itself — verified on a real boot in Stage D — and duplicating them is at
    /// best noise, at worst an unbootable VM.
    pub fn boot_args(&self) -> String {
        let (console, legacy) = match self.arch.as_str() {
            // aarch64 has no PS/2 controller and a different serial device.
            // Getting this wrong yields a VM that boots perfectly and prints
            // nothing, which is indistinguishable from a hang.
            "aarch64" => ("console=ttyAMA0", ""),
            _ => ("console=ttyS0", "i8042.noaux i8042.nomux i8042.nopnp i8042.dumbkbd"),
        };
        let ip = format!(
            "ip={}::{}:{}::eth0:off",
            self.guest_ip, self.host_ip, self.netmask
        );
        [console, "reboot=k", "panic=1", legacy, &format!("init={}", self.init), &ip]
            .iter()
            .filter(|s| !s.is_empty())
            .map(|s| s.to_string())
            .collect::<Vec<_>>()
            .join(" ")
    }

    pub fn api_socket(&self) -> PathBuf {
        self.run_dir.join("fc.sock")
    }
    pub fn vsock_path(&self) -> PathBuf {
        self.run_dir.join("v.sock")
    }
}

pub struct Slot {
    pub config: SlotConfig,
    pub state: SlotState,
    /// Guest-reported boot time. See docs/stage-g-result.md: this uses a
    /// different clock origin from the kernel's printk timestamps, so it is a
    /// lower bound rather than an absolute figure.
    pub boot_ms: u64,
    /// Host-side wall clock from spawn to `ready`. The difference between this
    /// and `boot_ms` is the platform's own overhead.
    pub spawn_to_ready_ms: u64,
    /// When this slot last finished an invocation, or booted. Drives idle
    /// reaping: a burst of traffic must not leave dozens of VMs resident an hour
    /// later.
    pub last_used: Instant,
    child: Option<Child>,
    api: FcApi,
    conn: Option<AgentConn>,
}

impl Slot {
    /// Spawn, configure and boot a microVM, returning once the agent is ready.
    ///
    /// On any failure the partially-created slot is torn down before the error
    /// is returned — a half-configured Firecracker process is still a process.
    pub async fn boot(config: SlotConfig) -> Result<Self, SlotError> {
        let started = Instant::now();
        tokio::fs::create_dir_all(&config.run_dir).await?;

        // Firecracker refuses to start when its API socket path already exists,
        // with an error naming the path but not the reason. A file left by a
        // SIGKILLed process is the usual cause.
        for p in [config.api_socket(), config.vsock_path()] {
            let _ = tokio::fs::remove_file(&p).await;
        }

        // Bound before the VM starts: the guest announces readiness within
        // ~100 ms and Firecracker refuses the connection if nothing is
        // listening, which would surface as a boot timeout on a healthy guest.
        let ready = ReadyListener::bind(config.vsock_path())?;

        let api = FcApi::new(config.api_socket());
        let mut slot = Slot {
            config,
            state: SlotState::Booting,
            boot_ms: 0,
            spawn_to_ready_ms: 0,
            last_used: Instant::now(),
            child: None,
            api,
            conn: None,
        };

        match slot.boot_inner(&ready, started).await {
            Ok(()) => Ok(slot),
            Err(e) => {
                // The single most important line in this module.
                slot.destroy().await;
                Err(e)
            }
        }
    }

    async fn boot_inner(&mut self, ready: &ReadyListener, started: Instant) -> Result<(), SlotError> {
        let cfg = self.config.clone();

        let child = Command::new(&cfg.firecracker_bin)
            .arg("--api-sock")
            .arg(cfg.api_socket())
            .stdout(Stdio::from(std::fs::File::create(cfg.run_dir.join("console.log"))?))
            .stderr(Stdio::from(std::fs::File::create(cfg.run_dir.join("fc.err"))?))
            .stdin(Stdio::null())
            .kill_on_drop(true)
            .spawn()
            .map_err(SlotError::Spawn)?;
        self.child = Some(child);

        self.api.wait_ready(Duration::from_secs(5)).await?;

        // Configured over the API rather than a config file so each failure is
        // attributable to the resource that caused it, instead of arriving as
        // one opaque error at boot.
        self.api
            .put(
                "/boot-source",
                &json!({
                    "kernel_image_path": cfg.kernel,
                    "boot_args": cfg.boot_args(),
                }),
            )
            .await?;

        self.api
            .put(
                "/drives/rootfs",
                &json!({
                    "drive_id": "rootfs",
                    "path_on_host": cfg.rootfs,
                    "is_root_device": true,
                    "is_read_only": true,
                }),
            )
            .await?;

        self.api
            .put(
                "/machine-config",
                &json!({
                    "vcpu_count": cfg.vcpus,
                    "mem_size_mib": cfg.mem_mib,
                    "smt": false,
                    // Not needed in Phase 1. Enabled because it is a Phase 3
                    // prerequisite and turning it on later means rebuilding the
                    // pool.
                    "track_dirty_pages": true,
                }),
            )
            .await?;

        self.api
            .put(
                "/network-interfaces/eth0",
                &json!({
                    "iface_id": "eth0",
                    "guest_mac": cfg.guest_mac,
                    "host_dev_name": cfg.tap,
                }),
            )
            .await?;

        self.api
            .put("/vsock", &json!({ "guest_cid": 3, "uds_path": cfg.vsock_path() }))
            .await?;

        self.api.action("InstanceStart").await?;

        let msg = match ready.wait(cfg.boot_timeout).await {
            Ok(m) => m,
            Err(VsockError::Timeout(d)) => {
                // Distinguish "the VM died" from "the VM is slow": both look
                // like a timeout from here, and they need different fixes.
                if let Some(reason) = self.exit_reason().await {
                    return Err(SlotError::ExitedDuringBoot(reason));
                }
                return Err(SlotError::BootTimeout(d));
            }
            Err(e) => return Err(e.into()),
        };

        match msg {
            Message::Ready { boot_ms, runtime, agent_version, .. } => {
                self.boot_ms = boot_ms;
                self.spawn_to_ready_ms = started.elapsed().as_millis() as u64;
                debug!(
                    slot = cfg.index, runtime, agent_version, boot_ms,
                    spawn_to_ready_ms = self.spawn_to_ready_ms,
                    "slot ready"
                );
                self.state = SlotState::Ready;
                self.last_used = Instant::now();
                Ok(())
            }
            other => Err(SlotError::Other(format!("expected ready, got {other:?}"))),
        }
    }

    /// Run one invocation.
    ///
    /// Returns the protocol message *and* whether the slot may be reused, so the
    /// caller cannot forget to ask. `ErrorType::slot_is_reusable` is the single
    /// definition of that rule, shared with the guest via `fcl-proto`.
    pub async fn invoke(
        &mut self,
        id: &str,
        payload: Value,
        deadline: Duration,
    ) -> (Message, bool) {
        self.state = SlotState::Busy;

        // Reconnect lazily and keep the connection for later invocations: this
        // avoids the CONNECT handshake on every warm call.
        if self.conn.is_none() {
            match AgentConn::connect_invoke(self.config.vsock_path()).await {
                Ok(c) => self.conn = Some(c),
                Err(e) => {
                    return (
                        Message::error(id, ErrorType::Runtime, format!("vsock connect: {e}")),
                        false,
                    )
                }
            }
        }

        let req = Message::Invoke {
            v: PROTOCOL_VERSION,
            id: id.to_string(),
            deadline_ms: deadline.as_millis() as u64,
            payload,
        };

        // The host timer is deliberately longer than the guest's, so the normal
        // path is the agent reporting a clean Timeout and the slot being
        // destroyed in a controlled way. This is the backstop for a guest too
        // wedged to report anything.
        let host_timeout = deadline + Duration::from_secs(2);

        let conn = self.conn.as_mut().expect("connection was just established");
        match conn.request(&req, host_timeout).await {
            Ok(msg) => {
                let reusable = match &msg {
                    Message::Response { .. } | Message::Pong { .. } => true,
                    Message::Error { error_type, .. } => error_type.slot_is_reusable(),
                    _ => false,
                };
                self.last_used = Instant::now();
                if reusable {
                    self.state = SlotState::Ready;
                } else {
                    self.state = SlotState::Draining;
                    // A slot that will be destroyed must not keep a connection
                    // that a later invocation could pick up.
                    self.conn = None;
                }
                (msg, reusable)
            }
            Err(e) => {
                self.conn = None;
                self.state = SlotState::Draining;
                (Message::error(id, ErrorType::Runtime, format!("vsock: {e}")), false)
            }
        }
    }

    /// Liveness check for a pooled slot.
    ///
    /// A slot that has sat idle may have died in ways nothing has noticed yet —
    /// the guest kernel panicked, the agent exited, the handler wedged. Handing
    /// such a slot to a real request turns a background failure into a user
    /// facing one, so idle slots are checked before they are dispatched to.
    ///
    /// Returns false on any failure, including a protocol reply that is not a
    /// `pong`: the point is "can this slot still serve", not "why not".
    pub async fn ping(&mut self, timeout: Duration) -> bool {
        let id = format!("hc-{}", self.config.index);
        if self.conn.is_none() {
            match AgentConn::connect_invoke(self.config.vsock_path()).await {
                Ok(c) => self.conn = Some(c),
                Err(_) => return false,
            }
        }
        let req = Message::Ping { v: PROTOCOL_VERSION, id: id.clone() };
        let conn = self.conn.as_mut().expect("connection was just established");
        match conn.request(&req, timeout).await {
            Ok(Message::Pong { id: got, .. }) if got == id => true,
            _ => {
                // A slot that failed a health check must not keep a connection a
                // later invocation could reuse.
                self.conn = None;
                false
            }
        }
    }

    /// How long this slot has been idle.
    pub fn idle_for(&self) -> Duration {
        self.last_used.elapsed()
    }

    /// Why the Firecracker process is gone, if it is.
    async fn exit_reason(&mut self) -> Option<String> {
        let child = self.child.as_mut()?;
        match child.try_wait() {
            Ok(Some(status)) => {
                let console = tokio::fs::read_to_string(self.config.run_dir.join("console.log"))
                    .await
                    .unwrap_or_default();
                // The last few console lines are what actually explain a guest
                // panic; the exit status alone never does.
                let tail: Vec<&str> = console.lines().rev().take(5).collect();
                Some(format!(
                    "{status}; last console lines: {}",
                    tail.into_iter().rev().collect::<Vec<_>>().join(" | ")
                ))
            }
            _ => None,
        }
    }

    /// Stop the VM and remove its sockets. Idempotent.
    pub async fn destroy(&mut self) {
        self.conn = None;
        if let Some(mut child) = self.child.take() {
            let _ = child.start_kill();
            // Bounded: a Firecracker that will not die must not block teardown
            // of everything else.
            let _ = tokio::time::timeout(Duration::from_secs(2), child.wait()).await;
        }
        for p in [self.config.api_socket(), self.config.vsock_path()] {
            let _ = tokio::fs::remove_file(&p).await;
        }
        let _ = tokio::fs::remove_file(crate::vsock::ready_socket_path(&self.config.vsock_path()))
            .await;
        self.state = SlotState::Dead;
    }
}

impl Drop for Slot {
    fn drop(&mut self) {
        // Backstop only: `destroy` is async and cannot be awaited here, so a
        // slot dropped without it leaks its sockets. `kill_on_drop(true)` on the
        // Child means the process itself still dies, which is the part that
        // matters.
        if self.state != SlotState::Dead {
            warn!(slot = self.config.index, "slot dropped without destroy(); relying on kill_on_drop");
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn cfg(arch: &str) -> SlotConfig {
        SlotConfig {
            index: 0,
            firecracker_bin: "/bin/firecracker".into(),
            kernel: "/k".into(),
            rootfs: "/r".into(),
            run_dir: "/run/slot0".into(),
            tap: "fc-tap0".into(),
            guest_ip: "172.16.0.2".into(),
            host_ip: "172.16.0.1".into(),
            netmask: "255.255.255.252".into(),
            guest_mac: "06:00:AC:10:00:02".into(),
            init: "/sbin/fc-agent".into(),
            vcpus: 1,
            mem_mib: 128,
            arch: arch.into(),
            boot_timeout: Duration::from_secs(10),
        }
    }

    #[test]
    fn boot_args_omit_what_firecracker_appends() {
        let a = cfg("x86_64").boot_args();
        // Verified on a real boot in Stage D: Firecracker adds both itself.
        assert!(!a.contains("root="), "{a}");
        assert!(!a.contains("pci=off"), "{a}");
    }

    #[test]
    fn boot_args_are_architecture_specific() {
        let x = cfg("x86_64").boot_args();
        assert!(x.contains("console=ttyS0"));
        assert!(x.contains("i8042.noaux"));

        let a = cfg("aarch64").boot_args();
        assert!(a.contains("console=ttyAMA0"));
        // aarch64 has no PS/2 controller; passing these is meaningless there.
        assert!(!a.contains("i8042"), "{a}");
        // No double spaces from the omitted group.
        assert!(!a.contains("  "), "{a}");
    }

    #[test]
    fn boot_args_carry_static_networking() {
        let a = cfg("x86_64").boot_args();
        assert!(a.contains("ip=172.16.0.2::172.16.0.1:255.255.255.252::eth0:off"), "{a}");
        assert!(a.contains("init=/sbin/fc-agent"), "{a}");
    }

    #[test]
    fn reusability_follows_the_shared_rule() {
        // Duplicating this logic in the control plane is how it drifts from the
        // guest, so it lives in fcl-proto and is only consulted here.
        assert!(ErrorType::Handler.slot_is_reusable());
        assert!(!ErrorType::Timeout.slot_is_reusable());
        assert!(!ErrorType::Protocol.slot_is_reusable());
    }
}
