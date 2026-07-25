//! `fcl-controlplane` — the daemon.
//!
//! Specified in docs/10-control-plane.md.

use std::path::PathBuf;

use anyhow::{Context, Result};
use clap::Parser;
use fcl_controlplane::{api, host_config, pool::Pool, HostProfile, Tunables};
use tracing::{info, warn};

#[derive(Parser, Debug)]
#[command(name = "fcl-controlplane", about = "firecracker-lambda control plane")]
struct Args {
    /// Repository root; artifacts/, bin/ and run/ are resolved from here.
    #[arg(long, env = "FCL_ROOT", default_value = ".")]
    root: PathBuf,

    /// HTTP bind address. Localhost by default — there is no authentication.
    #[arg(long, default_value = "127.0.0.1:8080")]
    listen: String,

    /// Host-wide ceiling on concurrent slots.
    ///
    /// Checked before any per-function limit. Without it, ten functions each
    /// allowed ten concurrent slots will cheerfully try to run a hundred VMs on
    /// a host that fits thirty.
    #[arg(long)]
    max_slots: Option<u32>,

    /// Seconds a warm slot may sit unused before being reaped down to
    /// `min_warm`. A burst of traffic should not leave dozens of VMs resident an
    /// hour later.
    #[arg(long, default_value_t = 300)]
    idle_ttl_s: u64,

    /// Seconds between maintenance passes: health-check idle slots, reap surplus.
    #[arg(long, default_value_t = 30)]
    maintenance_interval_s: u64,
}

#[tokio::main]
async fn main() -> Result<()> {
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "info,fcl_controlplane=debug".into()),
        )
        .init();

    let args = Args::parse();
    let root = args.root.canonicalize().unwrap_or(args.root.clone());

    let profile = HostProfile::load(&root.join("config/host-profile.env"))
        .context("loading the host profile")?;
    let tunables = Tunables {
        max_slots: args.max_slots,
        idle_ttl: std::time::Duration::from_secs(args.idle_ttl_s),
        maintenance_interval: std::time::Duration::from_secs(args.maintenance_interval_s),
    };
    let host = host_config(&root, &profile, &tunables)?;

    if !host.firecracker_bin.exists() {
        anyhow::bail!(
            "{} not found — run 'make firecracker'",
            host.firecracker_bin.display()
        );
    }

    info!(
        arch = %host.arch,
        kernel = %host.kernel.display(),
        max_slots = host.max_slots,
        cidr = %host.cidr_base,
        "control plane starting"
    );
    // Stated plainly at startup rather than buried in a document: a TAP device
    // must already exist for each slot index the pool may use, because creating
    // one needs root and this daemon deliberately does not have it.
    warn!("slots require pre-created TAP devices: make net-up SLOT=<n>");

    let pool = Pool::new(host);

    // Maintenance runs on its own task rather than being triggered by requests:
    // an idle pool is exactly the case that needs reaping, and by definition no
    // request is arriving to drive it.
    {
        let pool = pool.clone();
        let interval = tunables.maintenance_interval;
        let ttl = tunables.idle_ttl;
        info!(
            interval_s = interval.as_secs(),
            idle_ttl_s = ttl.as_secs(),
            "maintenance task started"
        );
        tokio::spawn(async move {
            let mut ticker = tokio::time::interval(interval);
            // The first tick fires immediately; skip it so startup is not
            // competing with the initial warm-pool fill.
            ticker.tick().await;
            loop {
                ticker.tick().await;
                let report = pool.maintain().await;
                if report.did_something() {
                    info!(
                        checked = report.checked,
                        reaped = report.reaped,
                        unhealthy = report.unhealthy,
                        "maintenance"
                    );
                }
            }
        });
    }

    let app = api::router(pool.clone());

    let listener = tokio::net::TcpListener::bind(&args.listen)
        .await
        .with_context(|| format!("binding {}", args.listen))?;
    info!(listen = %args.listen, "listening");

    axum::serve(listener, app)
        .with_graceful_shutdown(shutdown_signal())
        .await?;

    // Drain rather than exit: every slot is a Firecracker process that would
    // otherwise outlive us, and `make clean` would find them as orphans.
    info!("draining slots");
    pool.drain_all().await;
    info!("stopped");
    Ok(())
}

async fn shutdown_signal() {
    let ctrl_c = async {
        tokio::signal::ctrl_c().await.expect("install Ctrl-C handler");
    };
    let terminate = async {
        tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())
            .expect("install SIGTERM handler")
            .recv()
            .await;
    };
    tokio::select! {
        _ = ctrl_c => info!("SIGINT"),
        _ = terminate => info!("SIGTERM"),
    }
}
