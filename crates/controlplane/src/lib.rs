//! firecracker-lambda control plane.
//!
//! Exposed as a library so `crates/bench` can drive the supervision core
//! directly, without the HTTP layer in the way.
//!
//! Specified in docs/10-control-plane.md.

pub mod api;
pub mod fcapi;
pub mod pool;
pub mod slot;
pub mod vsock;

use std::path::{Path, PathBuf};
use std::time::Duration;

use anyhow::{Context, Result};

/// Values detected by `scripts/00-preflight.sh`.
///
/// Read rather than re-derived: preflight is the single place that decides what
/// this host looks like, and a second implementation is a second thing that can
/// disagree.
#[derive(Debug, Clone)]
pub struct HostProfile {
    pub arch: String,
    pub cidr_base: String,
    pub slot_vcpu: u32,
    pub slot_mem_mib: u32,
    pub max_slots: u32,
}

impl HostProfile {
    pub fn load(path: &Path) -> Result<Self> {
        let text = std::fs::read_to_string(path)
            .with_context(|| format!("reading {} — run 'make preflight'", path.display()))?;

        let get = |key: &str| -> Option<String> {
            text.lines()
                .filter(|l| !l.trim_start().starts_with('#'))
                .find_map(|l| l.trim().strip_prefix(&format!("{key}=")).map(str::to_owned))
        };

        Ok(Self {
            arch: get("FCL_ARCH").unwrap_or_else(|| std::env::consts::ARCH.to_string()),
            cidr_base: get("FCL_GUEST_CIDR_BASE")
                .context("FCL_GUEST_CIDR_BASE missing — re-run 'make preflight'")?,
            slot_vcpu: get("FCL_SLOT_VCPU").and_then(|v| v.parse().ok()).unwrap_or(1),
            slot_mem_mib: get("FCL_SLOT_MEM_MIB").and_then(|v| v.parse().ok()).unwrap_or(128),
            max_slots: get("FCL_MAX_SLOTS").and_then(|v| v.parse().ok()).unwrap_or(8),
        })
    }
}

/// Assemble a [`pool::HostConfig`] from the repository layout and host profile.
pub struct Tunables {
    pub max_slots: Option<u32>,
    pub idle_ttl: Duration,
    pub maintenance_interval: Duration,
}

impl Default for Tunables {
    fn default() -> Self {
        Self {
            max_slots: None,
            idle_ttl: Duration::from_secs(300),
            maintenance_interval: Duration::from_secs(30),
        }
    }
}

pub fn host_config(root: &Path, profile: &HostProfile, tun: &Tunables) -> Result<pool::HostConfig> {
    let artifacts = root.join("artifacts");
    let kernel = find_kernel(&artifacts)
        .context("no vmlinux-* in artifacts/ — run 'make artifacts'")?;

    Ok(pool::HostConfig {
        firecracker_bin: root.join("bin/firecracker"),
        kernel,
        artifacts_dir: artifacts,
        run_root: root.join("run"),
        arch: profile.arch.clone(),
        cidr_base: profile.cidr_base.clone(),
        vcpus: profile.slot_vcpu,
        max_slots: tun.max_slots.unwrap_or(profile.max_slots),
        boot_timeout: Duration::from_secs(10),
        idle_ttl: tun.idle_ttl,
        maintenance_interval: tun.maintenance_interval,
        // A healthy agent answers a ping in microseconds. A generous budget here
        // only delays noticing a slot that is already gone.
        health_timeout: Duration::from_secs(2),
    })
}

/// Locate the guest kernel by pattern rather than by pinned filename.
///
/// The version lives in `VERSIONS`, which this binary does not parse; globbing
/// keeps the two from drifting when the pin is bumped.
fn find_kernel(artifacts: &Path) -> Option<PathBuf> {
    let mut found: Vec<PathBuf> = std::fs::read_dir(artifacts)
        .ok()?
        .flatten()
        .map(|e| e.path())
        .filter(|p| {
            p.file_name()
                .and_then(|n| n.to_str())
                .is_some_and(|n| n.starts_with("vmlinux-") && !n.ends_with(".config"))
        })
        .collect();
    found.sort();
    found.pop()
}
