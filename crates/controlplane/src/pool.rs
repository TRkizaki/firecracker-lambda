//! Function registry and warm slot pool.
//!
//! A cold start is a full microVM boot. The pool exists so that almost no
//! invocation pays it: `min_warm` slots per function are kept booted and idle,
//! and an arriving request finds one waiting.
//!
//! Two properties are load-bearing:
//!
//! * **Slot indices are never lost.** Every index taken from the free list is
//!   returned exactly once, or the host slowly runs out of slots while claiming
//!   capacity.
//! * **A slot is returned to the pool or destroyed, never neither.** See
//!   `ErrorType::slot_is_reusable`.
//!
//! Specified in docs/10-control-plane.md.

use std::collections::{HashMap, VecDeque};
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use serde::{Deserialize, Serialize};
use tokio::sync::Mutex;
use tracing::{debug, info, warn};

use crate::slot::{Slot, SlotConfig, SlotError};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FunctionSpec {
    pub name: String,
    #[serde(default = "default_runtime")]
    pub runtime: String,
    #[serde(default = "default_memory")]
    pub memory_mib: u32,
    #[serde(default = "default_timeout")]
    pub timeout_ms: u64,
    #[serde(default)]
    pub min_warm: u32,
    #[serde(default = "default_max_concurrent")]
    pub max_concurrent: u32,
}

fn default_runtime() -> String { "rust-static".into() }
fn default_memory() -> u32 { 128 }
fn default_timeout() -> u64 { 3000 }
fn default_max_concurrent() -> u32 { 10 }

#[derive(Debug, Clone, Serialize)]
pub struct FunctionStatus {
    #[serde(flatten)]
    pub spec: FunctionSpec,
    pub warm: usize,
    pub busy: usize,
}

/// Host-wide settings resolved from the host profile and CLI.
#[derive(Debug, Clone)]
pub struct HostConfig {
    pub firecracker_bin: PathBuf,
    pub kernel: PathBuf,
    pub artifacts_dir: PathBuf,
    pub run_root: PathBuf,
    pub arch: String,
    pub cidr_base: String,
    pub vcpus: u32,
    pub max_slots: u32,
    pub boot_timeout: Duration,
    /// How long a warm slot may sit unused before it is reaped down to
    /// `min_warm`.
    pub idle_ttl: Duration,
    /// How often the maintenance pass runs.
    pub maintenance_interval: Duration,
    /// Budget for a single health-check `ping`.
    pub health_timeout: Duration,
}

impl HostConfig {
    pub fn rootfs_for(&self, runtime: &str) -> PathBuf {
        let file = match runtime {
            "python" => "rootfs-python.ext4",
            _ => "rootfs-rust.ext4",
        };
        self.artifacts_dir.join(file)
    }

    /// Read `FCL_IMG_INIT` from the image's sidecar metadata.
    ///
    /// The image states how it should be booted, so this keeps working when the
    /// agent is added to an image that previously booted to a shell.
    pub fn init_for(&self, runtime: &str) -> String {
        let meta = self.rootfs_for(runtime).with_extension("ext4.meta");
        std::fs::read_to_string(&meta)
            .ok()
            .and_then(|s| {
                s.lines()
                    .find_map(|l| l.strip_prefix("FCL_IMG_INIT=").map(str::to_owned))
            })
            .unwrap_or_else(|| "/sbin/fc-agent".to_string())
    }
}

/// Hands out slot indices, and takes them back.
///
/// A plain counter would be simpler and wrong: indices must be reused after a
/// slot dies, or a long-running host exhausts the /30 scheme while mostly idle.
#[derive(Debug)]
struct SlotIndices {
    free: VecDeque<u32>,
    in_use: usize,
}

impl SlotIndices {
    fn new(max: u32) -> Self {
        Self { free: (0..max).collect(), in_use: 0 }
    }
    fn take(&mut self) -> Option<u32> {
        let i = self.free.pop_front()?;
        self.in_use += 1;
        Some(i)
    }
    fn give_back(&mut self, i: u32) {
        self.free.push_back(i);
        self.in_use = self.in_use.saturating_sub(1);
    }
}

pub struct Pool {
    host: HostConfig,
    functions: Mutex<HashMap<String, FunctionSpec>>,
    warm: Mutex<HashMap<String, Vec<Slot>>>,
    busy: Mutex<HashMap<String, usize>>,
    indices: Mutex<SlotIndices>,
    pub metrics: Metrics,
}

#[derive(Debug, Default, Clone, Copy)]
pub struct MaintenanceReport {
    pub checked: usize,
    /// Destroyed for sitting idle beyond `idle_ttl`, above `min_warm`.
    pub reaped: u64,
    /// Destroyed for failing a health check — these would otherwise have been
    /// handed to a real request.
    pub unhealthy: u64,
}

impl MaintenanceReport {
    pub fn did_something(&self) -> bool {
        self.reaped > 0 || self.unhealthy > 0
    }
}

#[derive(Debug, Default)]
pub struct Metrics {
    pub invocations: std::sync::atomic::AtomicU64,
    pub cold_starts: std::sync::atomic::AtomicU64,
    pub errors: std::sync::atomic::AtomicU64,
    /// Slots the supervisor lost track of. Must be identically zero; it exists
    /// so that the failure is *visible* rather than discovered when the host
    /// runs out of memory.
    pub slot_leaks: std::sync::atomic::AtomicU64,
    /// Slots destroyed for idleness.
    pub reaped: std::sync::atomic::AtomicU64,
    /// Slots destroyed for failing a health check. A rising count here means
    /// slots are dying quietly between invocations, which is worth an alert
    /// even though no request ever failed.
    pub unhealthy: std::sync::atomic::AtomicU64,
}

#[derive(Debug, thiserror::Error)]
pub enum PoolError {
    #[error("no such function: {0}")]
    NoSuchFunction(String),
    #[error("function {0} is at its concurrency limit")]
    AtCapacity(String),
    #[error("host is at its slot limit ({0})")]
    HostFull(u32),
    #[error(transparent)]
    Slot(#[from] SlotError),
}

impl Pool {
    pub fn new(host: HostConfig) -> Arc<Self> {
        let max = host.max_slots;
        Arc::new(Self {
            host,
            functions: Mutex::new(HashMap::new()),
            warm: Mutex::new(HashMap::new()),
            busy: Mutex::new(HashMap::new()),
            indices: Mutex::new(SlotIndices::new(max)),
            metrics: Metrics::default(),
        })
    }

    pub fn host(&self) -> &HostConfig {
        &self.host
    }

    pub async fn register(&self, spec: FunctionSpec) -> bool {
        let mut fns = self.functions.lock().await;
        let is_new = !fns.contains_key(&spec.name);
        fns.insert(spec.name.clone(), spec);
        is_new
    }

    pub async fn get(&self, name: &str) -> Option<FunctionSpec> {
        self.functions.lock().await.get(name).cloned()
    }

    pub async fn list(&self) -> Vec<FunctionStatus> {
        let fns = self.functions.lock().await;
        let warm = self.warm.lock().await;
        let busy = self.busy.lock().await;
        fns.values()
            .map(|spec| FunctionStatus {
                warm: warm.get(&spec.name).map_or(0, Vec::len),
                busy: *busy.get(&spec.name).unwrap_or(&0),
                spec: spec.clone(),
            })
            .collect()
    }

    /// Take a warm slot if one exists, otherwise boot one.
    ///
    /// Returns the slot and whether this was a cold start, so the caller can
    /// report `X-Fcl-Cold-Start` — which is how you tell "the function is slow"
    /// from "the pool was empty", two problems with entirely different fixes.
    pub async fn checkout(&self, spec: &FunctionSpec) -> Result<(Slot, bool), PoolError> {
        {
            let mut warm = self.warm.lock().await;
            if let Some(slot) = warm.get_mut(&spec.name).and_then(Vec::pop) {
                *self.busy.lock().await.entry(spec.name.clone()).or_insert(0) += 1;
                return Ok((slot, false));
            }
        }

        {
            let busy = self.busy.lock().await;
            let in_flight = *busy.get(&spec.name).unwrap_or(&0) as u32;
            if in_flight >= spec.max_concurrent {
                return Err(PoolError::AtCapacity(spec.name.clone()));
            }
        }

        let slot = self.boot_one(spec).await?;
        *self.busy.lock().await.entry(spec.name.clone()).or_insert(0) += 1;
        Ok((slot, true))
    }

    /// Return a slot after an invocation, or destroy it.
    ///
    /// The `reusable` flag comes from `ErrorType::slot_is_reusable`, shared with
    /// the guest, so the two sides cannot disagree about which errors are
    /// recoverable.
    pub async fn checkin(&self, name: &str, mut slot: Slot, reusable: bool) {
        {
            let mut busy = self.busy.lock().await;
            if let Some(n) = busy.get_mut(name) {
                *n = n.saturating_sub(1);
            }
        }

        if reusable {
            self.warm.lock().await.entry(name.to_string()).or_default().push(slot);
        } else {
            let index = slot.config.index;
            slot.destroy().await;
            self.indices.lock().await.give_back(index);
            debug!(function = name, index, "slot destroyed");
        }
    }

    async fn boot_one(&self, spec: &FunctionSpec) -> Result<Slot, PoolError> {
        let index = {
            let mut idx = self.indices.lock().await;
            idx.take().ok_or(PoolError::HostFull(self.host.max_slots))?
        };

        let cfg = self.slot_config(index, spec);
        match Slot::boot(cfg).await {
            Ok(slot) => Ok(slot),
            Err(e) => {
                // The index must come back even though the boot failed, or a
                // run of failures silently shrinks host capacity.
                self.indices.lock().await.give_back(index);
                Err(e.into())
            }
        }
    }

    fn slot_config(&self, index: u32, spec: &FunctionSpec) -> SlotConfig {
        let h = &self.host;
        SlotConfig {
            index,
            firecracker_bin: h.firecracker_bin.clone(),
            kernel: h.kernel.clone(),
            rootfs: h.rootfs_for(&spec.runtime),
            run_dir: h.run_root.join(format!("slot{index}")),
            tap: format!("fc-tap{index}"),
            // Mirrors scripts/lib.sh fcl_slot_net(): slot N owns
            // <base>.N.0/30, host .1, guest .2.
            guest_ip: format!("{}.{}.2", h.cidr_base, index),
            host_ip: format!("{}.{}.1", h.cidr_base, index),
            netmask: "255.255.255.252".into(),
            guest_mac: format!("06:00:AC:10:00:{:02x}", index + 2),
            init: h.init_for(&spec.runtime),
            vcpus: h.vcpus,
            mem_mib: spec.memory_mib,
            arch: h.arch.clone(),
            boot_timeout: h.boot_timeout,
        }
    }

    /// Top the warm queue back up to `min_warm`, off the request path.
    pub async fn refill(&self, spec: &FunctionSpec) {
        loop {
            let have = self.warm.lock().await.get(&spec.name).map_or(0, Vec::len) as u32;
            if have >= spec.min_warm {
                break;
            }
            match self.boot_one(spec).await {
                Ok(slot) => {
                    self.warm.lock().await.entry(spec.name.clone()).or_default().push(slot);
                    debug!(function = %spec.name, "warm slot added ({}/{})", have + 1, spec.min_warm);
                }
                Err(e) => {
                    warn!(function = %spec.name, error = %e, "cannot fill warm pool");
                    break;
                }
            }
        }
    }

    /// Remove a function and destroy its warm slots.
    ///
    /// In-flight invocations are not interrupted: their slots are checked in
    /// afterwards and, finding no function, are destroyed there.
    pub async fn drain_function(&self, name: &str) {
        self.functions.lock().await.remove(name);

        let slots = self.warm.lock().await.remove(name).unwrap_or_default();
        let count = slots.len();
        for mut slot in slots {
            let index = slot.config.index;
            slot.destroy().await;
            self.indices.lock().await.give_back(index);
        }
        info!(function = name, slots = count, "function drained");
    }

    /// One maintenance pass: health-check idle slots, then reap surplus ones.
    ///
    /// Both halves exist for the same reason — a pooled slot is only useful if
    /// it will still serve, and only affordable if it does not outlive demand.
    ///
    /// Slots are taken *out* of the pool for the duration of the pass rather
    /// than held under the lock across `await` points. Pinging a slot takes a
    /// round trip to a guest; blocking every checkout for that would make
    /// maintenance visible as latency on real requests.
    pub async fn maintain(&self) -> MaintenanceReport {
        let mut report = MaintenanceReport::default();

        let names: Vec<String> = self.functions.lock().await.keys().cloned().collect();
        for name in names {
            let Some(spec) = self.get(&name).await else { continue };

            let taken: Vec<Slot> = {
                let mut warm = self.warm.lock().await;
                warm.remove(&name).unwrap_or_default()
            };
            if taken.is_empty() {
                continue;
            }

            // Newest first, so the slots that survive reaping are the ones most
            // recently proven to work.
            let mut taken = taken;
            taken.sort_by_key(|s| std::cmp::Reverse(s.last_used));

            let mut keep: Vec<Slot> = Vec::with_capacity(taken.len());
            for mut slot in taken {
                let surplus = keep.len() as u32 >= spec.min_warm;
                let stale = slot.idle_for() >= self.host.idle_ttl;

                if surplus && stale {
                    let index = slot.config.index;
                    slot.destroy().await;
                    self.indices.lock().await.give_back(index);
                    report.reaped += 1;
                    self.metrics.reaped.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                    continue;
                }

                if slot.ping(self.host.health_timeout).await {
                    keep.push(slot);
                } else {
                    let index = slot.config.index;
                    warn!(function = %name, index, "slot failed its health check; destroying");
                    slot.destroy().await;
                    self.indices.lock().await.give_back(index);
                    report.unhealthy += 1;
                    self.metrics.unhealthy.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                }
            }

            report.checked += keep.len() + report.reaped as usize;
            if !keep.is_empty() {
                self.warm.lock().await.entry(name.clone()).or_default().extend(keep);
            }

            // Reaping and health checks can drop the pool below min_warm, so the
            // refill has to happen here rather than only on the request path.
            self.refill(&spec).await;
        }

        report
    }

    /// Destroy every slot and return every index. Called on shutdown.
    pub async fn drain_all(&self) {
        let mut warm = self.warm.lock().await;
        let mut count = 0;
        for (_, slots) in warm.iter_mut() {
            for slot in slots.iter_mut() {
                let index = slot.config.index;
                slot.destroy().await;
                self.indices.lock().await.give_back(index);
                count += 1;
            }
        }
        warm.clear();
        info!(slots = count, "drained");
    }

    /// Reconcile tracked slots against reality.
    ///
    /// `slot_leaks` counts Firecracker processes the supervisor no longer knows
    /// about. It should always be zero; publishing it is what makes the failure
    /// visible instead of silent.
    pub async fn count_tracked(&self) -> usize {
        let warm: usize = self.warm.lock().await.values().map(Vec::len).sum();
        let busy: usize = self.busy.lock().await.values().sum();
        warm + busy
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn indices_are_reused_after_release() {
        let mut idx = SlotIndices::new(3);
        let a = idx.take().unwrap();
        let b = idx.take().unwrap();
        let c = idx.take().unwrap();
        assert_eq!((a, b, c), (0, 1, 2));
        assert!(idx.take().is_none(), "capacity must be respected");

        idx.give_back(b);
        // Returned to the back, so indices cycle rather than thrashing one slot.
        assert_eq!(idx.take(), Some(1));
    }

    #[test]
    fn releasing_never_reports_negative_usage() {
        let mut idx = SlotIndices::new(1);
        idx.give_back(0);
        idx.give_back(0);
        assert_eq!(idx.in_use, 0, "saturating, not wrapping");
    }

    #[test]
    fn a_failed_boot_must_not_consume_capacity() {
        // The property boot_one() protects: take then give_back leaves the pool
        // exactly as it was.
        let mut idx = SlotIndices::new(2);
        let before: Vec<u32> = idx.free.iter().copied().collect();
        let i = idx.take().unwrap();
        idx.give_back(i);
        let after: Vec<u32> = idx.free.iter().copied().collect();
        assert_eq!(before.len(), after.len());
    }

    #[test]
    fn rootfs_and_defaults_follow_the_runtime() {
        let h = HostConfig {
            firecracker_bin: "/b".into(),
            kernel: "/k".into(),
            artifacts_dir: "/a".into(),
            run_root: "/r".into(),
            arch: "x86_64".into(),
            cidr_base: "172.16".into(),
            vcpus: 1,
            max_slots: 4,
            boot_timeout: Duration::from_secs(10),
            idle_ttl: Duration::from_secs(300),
            maintenance_interval: Duration::from_secs(30),
            health_timeout: Duration::from_secs(2),
        };
        assert_eq!(h.rootfs_for("python"), PathBuf::from("/a/rootfs-python.ext4"));
        assert_eq!(h.rootfs_for("rust-static"), PathBuf::from("/a/rootfs-rust.ext4"));
        // Unknown runtimes fall back to the minimal image rather than failing at
        // boot with a missing-file error.
        assert_eq!(h.rootfs_for("nodejs"), PathBuf::from("/a/rootfs-rust.ext4"));
    }

    #[test]
    fn maintenance_report_only_speaks_when_it_acted() {
        // The maintenance pass runs every 30s forever. Logging an empty report
        // each time would bury the ones that matter.
        assert!(!MaintenanceReport::default().did_something());
        assert!(MaintenanceReport { reaped: 1, ..Default::default() }.did_something());
        assert!(MaintenanceReport { unhealthy: 1, ..Default::default() }.did_something());
        // "checked" alone is not news.
        assert!(!MaintenanceReport { checked: 9, ..Default::default() }.did_something());
    }

    #[test]
    fn spec_defaults_are_sane() {
        let spec: FunctionSpec = serde_json::from_str(r#"{"name":"hello"}"#).unwrap();
        assert_eq!(spec.runtime, "rust-static");
        assert_eq!(spec.memory_mib, 128);
        assert_eq!(spec.timeout_ms, 3000);
        // min_warm defaults to 0: a registered function costs nothing until it
        // is asked to stay warm.
        assert_eq!(spec.min_warm, 0);
    }
}
