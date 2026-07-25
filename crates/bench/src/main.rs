//! Concurrent cold-boot load harness.
//!
//! Drives the supervision core directly, without the HTTP layer in the way, so
//! the numbers describe slot lifecycle rather than axum.
//!
//! This replaces the measurement value the cancelled Go/Rust bake-off would have
//! provided — see docs/09-language-decision.md — against code that ships rather
//! than code written to be thrown away.
//!
//! **Requires a TAP device per slot index**, created by `make net-up SLOT=<n>`.
//! Creating them needs root, which this binary deliberately does not have, so it
//! checks up front and says which are missing rather than failing N times.

use std::path::PathBuf;
use std::time::{Duration, Instant};

use anyhow::{Context, Result};
use clap::Parser;
use fcl_controlplane::{
    host_config,
    pool::{FunctionSpec, Pool},
    HostProfile, Tunables,
};

#[derive(Parser, Debug)]
#[command(name = "fcl-bench", about = "concurrent cold-boot benchmark")]
struct Args {
    #[arg(long, env = "FCL_ROOT", default_value = ".")]
    root: PathBuf,

    /// Concurrency levels to measure.
    #[arg(long, value_delimiter = ',', default_value = "1,2,4")]
    levels: Vec<u32>,

    #[arg(long, default_value = "rust-static")]
    runtime: String,

    /// Invocations per slot after it becomes ready.
    #[arg(long, default_value_t = 3)]
    invokes: u32,
}

#[tokio::main]
async fn main() -> Result<()> {
    let args = Args::parse();
    let root = args.root.canonicalize().unwrap_or(args.root.clone());

    let profile = HostProfile::load(&root.join("config/host-profile.env"))?;
    let max_needed = args.levels.iter().copied().max().unwrap_or(1);
    let host = host_config(
        &root,
        &profile,
        &Tunables { max_slots: Some(max_needed), ..Default::default() },
    )?;

    // Checked once, up front: N boot failures that all say "no such device" are
    // far less useful than one message naming the missing TAPs.
    let missing: Vec<String> = (0..max_needed)
        .map(|i| format!("fc-tap{i}"))
        .filter(|t| !std::path::Path::new(&format!("/sys/class/net/{t}")).exists())
        .collect();
    if !missing.is_empty() {
        anyhow::bail!(
            "missing TAP devices: {}\ncreate them with: {}",
            missing.join(" "),
            (0..max_needed)
                .map(|i| format!("make net-up SLOT={i}"))
                .collect::<Vec<_>>()
                .join(" && ")
        );
    }

    println!("host   {} {}", profile.arch, host.kernel.display());
    println!("virt   {}", detect_virt());
    println!(
        "        {:>4}  {:>10}  {:>10}  {:>10}  {:>8}",
        "N", "boot p50", "boot max", "invoke p50", "leaked"
    );

    for &n in &args.levels {
        run_level(&root, &host, &args, n).await?;
    }
    Ok(())
}

async fn run_level(
    _root: &std::path::Path,
    host: &fcl_controlplane::pool::HostConfig,
    args: &Args,
    n: u32,
) -> Result<()> {
    let mut host = host.clone();
    host.max_slots = n;
    let pool = Pool::new(host);

    let spec = FunctionSpec {
        name: format!("bench{n}"),
        runtime: args.runtime.clone(),
        memory_mib: if args.runtime == "python" { 256 } else { 128 },
        timeout_ms: 5000,
        min_warm: 0,
        max_concurrent: n,
    };
    pool.register(spec.clone()).await;

    // All N boots started at once: the point is contention, not a serial sum.
    let mut tasks = Vec::new();
    for _ in 0..n {
        let pool = pool.clone();
        let spec = spec.clone();
        let invokes = args.invokes;
        tasks.push(tokio::spawn(async move {
            let t0 = Instant::now();
            let (mut slot, _cold) = pool.checkout(&spec).await.context("checkout")?;
            let boot = t0.elapsed();

            let mut rtts = Vec::new();
            for i in 0..invokes {
                let t = Instant::now();
                let (_msg, reusable) = slot
                    .invoke(
                        &format!("bench-{i}"),
                        serde_json::json!({ "name": "bench" }),
                        Duration::from_secs(5),
                    )
                    .await;
                rtts.push(t.elapsed());
                if !reusable {
                    break;
                }
            }
            pool.checkin(&spec.name, slot, false).await;
            Ok::<_, anyhow::Error>((boot, rtts))
        }));
    }

    let mut boots = Vec::new();
    let mut rtts = Vec::new();
    for t in tasks {
        match t.await {
            Ok(Ok((b, r))) => {
                boots.push(b);
                rtts.extend(r);
            }
            Ok(Err(e)) => eprintln!("  slot failed: {e:#}"),
            Err(e) => eprintln!("  task panicked: {e}"),
        }
    }

    // The property that matters more than any latency number: everything the
    // harness created was also destroyed.
    let leaked = pool.count_tracked().await;
    pool.drain_all().await;

    println!(
        "        {:>4}  {:>9}ms  {:>9}ms  {:>9}ms  {:>8}",
        n,
        p50(&mut boots).as_millis(),
        boots.iter().max().copied().unwrap_or_default().as_millis(),
        p50(&mut rtts).as_millis(),
        leaked
    );
    Ok(())
}

fn p50(v: &mut [Duration]) -> Duration {
    if v.is_empty() {
        return Duration::ZERO;
    }
    v.sort_unstable();
    v[v.len() / 2]
}

/// Stamped on every result: numbers from a nested host are not comparable with
/// bare metal, because nesting taxes exactly the VM exits that dominate boot.
fn detect_virt() -> String {
    std::process::Command::new("systemd-detect-virt")
        .output()
        .ok()
        .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "unknown".into())
}
