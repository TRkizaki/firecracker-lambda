//! `fc-agent` — PID 1 inside a firecracker-lambda microVM.
//!
//! There is no init system. The kernel executes this binary directly via
//! `init=/sbin/fc-agent`, which is most of the difference between a ~1 second
//! boot and a ~125 ms one.
//!
//! Responsibilities, in order:
//!
//! 1. Mount the pseudo-filesystems the guest needs.
//! 2. Start the handler process and keep it alive across invocations.
//! 3. Announce readiness to the host on vsock port 51.
//! 4. Serve invocations on vsock port 52, forever.
//!
//! Being PID 1 has two consequences worth stating. Returning from `main` makes
//! the kernel panic with `Attempted to kill init`, so every error path reports
//! before it dies. And orphaned processes are reparented here, so they must be
//! reaped or they accumulate as zombies.
//!
//! Specified in docs/07-agent-protocol.md.

use std::ffi::CString;
use std::io::{BufRead, BufReader, Write};
use std::process::{Child, ChildStdin, Command, Stdio};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError};
use std::time::{Duration, Instant};

use fcl_proto::{
    ErrorType, HandlerContext, HandlerReply, HandlerRequest, Message, HOST_CID,
    MAX_MESSAGE_BYTES, PORT_INVOKE, PORT_READY, PROTOCOL_VERSION,
};
use serde_json::Value;
use vsock::{VsockListener, VsockStream};

const HANDLER_BIN: &str = "/opt/handler";
const PYTHON_RUNTIME: &str = "/opt/runtime.py";
const PYTHON_BIN: &str = "/usr/bin/python3";

macro_rules! log {
    ($($arg:tt)*) => {{
        eprint!("fc-agent: ");
        eprintln!($($arg)*);
    }};
}

fn main() {
    match run() {
        Ok(()) => {
            // serve() never returns normally, so reaching here is itself a bug.
            log!("FATAL: serve loop exited");
        }
        Err(e) => log!("FATAL: {e}"),
    }
    // Let the console drain before dying. The process then exits, the kernel
    // panics (panic=1 reboot=k), the VM stops, and the host observes Firecracker
    // exit — which is how the control plane learns a slot is gone.
    std::thread::sleep(Duration::from_millis(250));
    std::process::exit(1);
}

fn run() -> Result<(), String> {
    mount_pseudo_filesystems();

    let runtime = detect_runtime()?;
    log!("runtime={runtime}");

    // Started before announcing readiness, so a failure to launch the handler is
    // reported as a boot failure rather than as a broken first invocation.
    //
    // Note what this does *not* guarantee: spawn() returns as soon as the
    // process exists, not once it can serve. A CPython handler is still
    // importing at this point, so its first invocation waits for that — which is
    // the behaviour docs/08-runtimes.md documents ("the first invocation on a
    // slot is slower"). Making `ready` mean "handler is serving" would need the
    // handler to signal back, which would break the property that any static ELF
    // speaking the protocol works unmodified.
    let mut handler = Handler::start(&runtime)?;

    let boot_ms = boot_ms();
    announce_ready(&runtime, boot_ms)?;
    log!("ready in {boot_ms}ms, listening on vsock:{PORT_INVOKE}");

    serve(&mut handler, &runtime)
}

// ------------------------------------------------------------------ mounts ---

/// Mount `/proc`, `/sys` and a tmpfs on `/tmp`.
///
/// `/dev` is already mounted: the guest kernel is built with
/// `CONFIG_DEVTMPFS_MOUNT=y`, so it mounts devtmpfs before running init. Without
/// that there would be no `/dev/console` and this program would have no stdio at
/// all — a silent failure with nothing to diagnose.
fn mount_pseudo_filesystems() {
    for (src, target, fstype) in [
        ("proc", "/proc", "proc"),
        ("sysfs", "/sys", "sysfs"),
        ("tmpfs", "/tmp", "tmpfs"),
        ("devtmpfs", "/dev", "devtmpfs"),
    ] {
        match mount(src, target, fstype) {
            Ok(()) => {}
            // EBUSY means it is already mounted, which is expected for /dev.
            Err(e) if e.raw_os_error() == Some(libc::EBUSY) => {}
            Err(e) => log!("warning: mount {target} failed: {e}"),
        }
    }
}

fn mount(src: &str, target: &str, fstype: &str) -> std::io::Result<()> {
    let (s, t, f) = (
        CString::new(src).unwrap(),
        CString::new(target).unwrap(),
        CString::new(fstype).unwrap(),
    );
    let rc = unsafe {
        libc::mount(s.as_ptr(), t.as_ptr(), f.as_ptr(), 0, std::ptr::null())
    };
    if rc == 0 {
        Ok(())
    } else {
        Err(std::io::Error::last_os_error())
    }
}

/// Milliseconds since kernel start, from `/proc/uptime`.
///
/// Measured inside the guest, so it excludes Firecracker startup and host-side
/// setup. The control plane times spawn→ready separately; the difference between
/// the two is the platform's own overhead, which is the number worth watching.
fn boot_ms() -> u64 {
    std::fs::read_to_string("/proc/uptime")
        .ok()
        .and_then(|s| s.split_whitespace().next().map(str::to_owned))
        .and_then(|s| s.parse::<f64>().ok())
        .map(|secs| (secs * 1000.0) as u64)
        .unwrap_or(0)
}

// ----------------------------------------------------------------- runtime ---

/// Decide which runtime this image provides by looking at what is present.
///
/// Derived rather than configured: the image already encodes the answer, and a
/// second source of truth is a second thing that can disagree.
fn detect_runtime() -> Result<String, String> {
    let has_python = std::path::Path::new(PYTHON_RUNTIME).exists()
        && std::path::Path::new(PYTHON_BIN).exists();
    if has_python {
        return Ok("python".to_string());
    }
    if std::path::Path::new(HANDLER_BIN).exists() {
        return Ok("rust-static".to_string());
    }
    Err(format!(
        "no handler found: expected {HANDLER_BIN} or {PYTHON_RUNTIME} with {PYTHON_BIN}"
    ))
}

// ----------------------------------------------------------------- handler ---

/// The user's function, kept alive across invocations.
///
/// This is Lambda's execution-context reuse: anything initialised at startup is
/// paid for once. Global state therefore persists between invocations of the
/// same function, which is intended behaviour and documented as such.
struct Handler {
    child: Child,
    stdin: ChildStdin,
    /// Lines from the handler's stdout, produced by a reader thread.
    ///
    /// A thread rather than non-blocking I/O because the deadline needs a
    /// *timeout on a read*, and `recv_timeout` gives that for free. The thread
    /// lives as long as the handler.
    rx: Receiver<std::io::Result<String>>,
    pid: i32,
    alive: bool,
}

impl Handler {
    fn start(runtime: &str) -> Result<Self, String> {
        let mut cmd = match runtime {
            "python" => {
                let mut c = Command::new(PYTHON_BIN);
                c.arg(PYTHON_RUNTIME);
                c
            }
            _ => Command::new(HANDLER_BIN),
        };

        // stderr is inherited so handler logs reach the console, and stdout is
        // reserved for the protocol. A stray print on stdout corrupts the
        // stream; the Python shim redirects stdout to stderr to prevent exactly
        // that.
        let mut child = cmd
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::inherit())
            .spawn()
            .map_err(|e| format!("cannot start handler for runtime {runtime}: {e}"))?;

        let pid = child.id() as i32;
        let stdin = child.stdin.take().ok_or("handler stdin unavailable")?;
        let stdout = child.stdout.take().ok_or("handler stdout unavailable")?;

        let (tx, rx) = mpsc::channel();
        std::thread::spawn(move || {
            let mut reader = BufReader::new(stdout);
            loop {
                let mut line = String::new();
                match reader.read_line(&mut line) {
                    Ok(0) => break, // handler closed stdout
                    Ok(_) => {
                        if tx.send(Ok(line)).is_err() {
                            break;
                        }
                    }
                    Err(e) => {
                        let _ = tx.send(Err(e));
                        break;
                    }
                }
            }
        });

        log!("handler started, pid {pid}");
        Ok(Handler { child, stdin, rx, pid, alive: true })
    }

    /// Run one invocation, enforcing `deadline_ms`.
    fn invoke(&mut self, req: &HandlerRequest) -> Result<HandlerReply, (ErrorType, String)> {
        if !self.alive {
            return Err((ErrorType::Runtime, "handler process is not running".into()));
        }

        let line = serde_json::to_string(req)
            .map_err(|e| (ErrorType::Runtime, format!("cannot encode request: {e}")))?;

        // Both writes must succeed *and* flush. Without the flush the request
        // sits in a buffer, the handler never sees it, and the invocation times
        // out with nothing in any log explaining why.
        writeln!(self.stdin, "{line}")
            .and_then(|()| self.stdin.flush())
            .map_err(|e| {
                self.alive = false;
                (ErrorType::Runtime, format!("cannot write to handler: {e}"))
            })?;

        match self.rx.recv_timeout(Duration::from_millis(req.deadline_ms)) {
            Ok(Ok(reply_line)) => {
                if reply_line.len() > MAX_MESSAGE_BYTES {
                    self.alive = false;
                    return Err((ErrorType::Protocol, "handler reply exceeds 1 MiB".into()));
                }
                serde_json::from_str::<HandlerReply>(reply_line.trim())
                    .map_err(|e| (ErrorType::Protocol, format!("malformed handler reply: {e}")))
            }
            Ok(Err(e)) => {
                self.alive = false;
                Err((ErrorType::Runtime, format!("handler stdout error: {e}")))
            }
            Err(RecvTimeoutError::Timeout) => {
                // The handler's state is now unknown, so it is killed and the
                // slot is destroyed rather than reused.
                self.kill();
                Err((ErrorType::Timeout, format!("exceeded {}ms", req.deadline_ms)))
            }
            Err(RecvTimeoutError::Disconnected) => {
                self.alive = false;
                Err((ErrorType::Runtime, "handler exited".into()))
            }
        }
    }

    fn kill(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
        self.alive = false;
    }
}

// -------------------------------------------------------------------- vsock --

/// Guest → host, once: "I can serve invocations."
///
/// Guest-initiated rather than the host polling port 52, so the host learns at
/// the earliest possible instant and gets `boot_ms` for free. Firecracker maps
/// this to the host-side socket `<uds_path>_51`.
fn announce_ready(runtime: &str, boot_ms: u64) -> Result<(), String> {
    let msg = Message::ready(runtime, boot_ms);
    let line = serde_json::to_string(&msg).map_err(|e| e.to_string())?;

    let mut stream = VsockStream::connect_with_cid_port(HOST_CID, PORT_READY)
        .map_err(|e| format!("cannot reach host on vsock:{PORT_READY}: {e} \
                              (is the host listening on <uds_path>_{PORT_READY}?)"))?;
    stream
        .write_all(format!("{line}\n").as_bytes())
        .map_err(|e| format!("cannot send ready: {e}"))?;
    stream.flush().map_err(|e| e.to_string())?;
    Ok(())
}

/// Accept connections on [`PORT_INVOKE`] forever.
///
/// Strictly sequential: one connection, one message, one reply, then the next.
/// With a single vCPU and a single handler process there is nothing to gain from
/// concurrency, and a sequential protocol has no request-correlation bugs to
/// have — which matters for a program with no way to attach a debugger.
fn serve(handler: &mut Handler, runtime: &str) -> Result<(), String> {
    let listener = VsockListener::bind_with_cid_port(libc::VMADDR_CID_ANY, PORT_INVOKE)
        .map_err(|e| format!("cannot listen on vsock:{PORT_INVOKE}: {e}"))?;

    for conn in listener.incoming() {
        match conn {
            Ok(stream) => {
                if let Err(e) = handle_connection(stream, handler, runtime) {
                    log!("connection ended: {e}");
                }
            }
            Err(e) => log!("accept failed: {e}"),
        }
        reap_orphans(handler);
    }
    Err("vsock listener closed".into())
}

fn handle_connection(
    stream: VsockStream,
    handler: &mut Handler,
    runtime: &str,
) -> Result<(), String> {
    let mut writer = stream.try_clone().map_err(|e| e.to_string())?;
    let reader = BufReader::new(stream);

    // The control plane may send many sequential requests on one connection, or
    // one per connection. Both are supported; pooled slots use the former to
    // avoid the CONNECT handshake on every call.
    for line in reader.lines() {
        let line = line.map_err(|e| e.to_string())?;
        if line.trim().is_empty() {
            continue;
        }
        if line.len() > MAX_MESSAGE_BYTES {
            return Err("message exceeds 1 MiB".into());
        }

        let reply = dispatch(&line, handler, runtime);
        let out = serde_json::to_string(&reply).map_err(|e| e.to_string())?;
        writeln!(writer, "{out}").map_err(|e| e.to_string())?;
        writer.flush().map_err(|e| e.to_string())?;
    }
    Ok(())
}

fn dispatch(line: &str, handler: &mut Handler, runtime: &str) -> Message {
    let msg: Message = match serde_json::from_str(line) {
        Ok(m) => m,
        Err(e) => {
            return Message::error("", ErrorType::Protocol, format!("unparseable message: {e}"))
        }
    };

    if msg.version() != PROTOCOL_VERSION {
        return Message::error(
            "",
            ErrorType::Protocol,
            format!("unsupported protocol version {}", msg.version()),
        );
    }

    match msg {
        Message::Ping { id, .. } => Message::Pong { v: PROTOCOL_VERSION, id },

        Message::Invoke { id, deadline_ms, payload, .. } => {
            invoke(handler, runtime, id, deadline_ms, payload)
        }

        other => Message::error(
            "",
            ErrorType::Protocol,
            format!("unexpected message for the guest: {other:?}"),
        ),
    }
}

fn invoke(
    handler: &mut Handler,
    runtime: &str,
    id: String,
    deadline_ms: u64,
    payload: Value,
) -> Message {
    let req = HandlerRequest {
        id: id.clone(),
        deadline_ms,
        payload,
        context: HandlerContext {
            function: std::env::var("FCL_FUNCTION").unwrap_or_else(|_| "unknown".into()),
            runtime: runtime.to_string(),
            memory_mib: total_memory_mib(),
        },
    };

    let started = Instant::now();
    let result = handler.invoke(&req);
    let duration_ms = started.elapsed().as_millis() as u64;

    // Cleared after every invocation, so scratch space never leaks between them.
    // Process memory is deliberately *not* cleared — that is the execution
    // context, and reusing it is the point.
    clear_tmp();

    match result {
        Ok(reply) => {
            if reply.id != id {
                return Message::error(
                    id,
                    ErrorType::Protocol,
                    format!("handler replied with id {:?}", reply.id),
                );
            }
            if let Some(err) = reply.error {
                return Message::error(id, err.kind, err.message).with_stack(err.stack);
            }
            Message::response(
                id,
                reply.status.unwrap_or(200),
                reply.body.unwrap_or(Value::Null),
                duration_ms,
            )
        }
        Err((kind, message)) => Message::error(id, kind, message),
    }
}

// ------------------------------------------------------------------ housekeeping

fn clear_tmp() {
    if let Ok(entries) = std::fs::read_dir("/tmp") {
        for entry in entries.flatten() {
            let p = entry.path();
            let _ = if p.is_dir() {
                std::fs::remove_dir_all(&p)
            } else {
                std::fs::remove_file(&p)
            };
        }
    }
}

fn total_memory_mib() -> u64 {
    std::fs::read_to_string("/proc/meminfo")
        .ok()
        .and_then(|s| {
            s.lines()
                .find(|l| l.starts_with("MemTotal:"))
                .and_then(|l| l.split_whitespace().nth(1).map(str::to_owned))
        })
        .and_then(|kb| kb.parse::<u64>().ok())
        .map(|kb| kb / 1024)
        .unwrap_or(0)
}

/// Reap children reparented to PID 1.
///
/// If the handler forks and its children outlive it, they become ours. Without
/// this they accumulate as zombies for the life of the slot.
///
/// `waitpid(-1)` can also collect the handler itself, which would make a later
/// `Child::wait` fail — so a matching pid is treated as authoritative news that
/// the handler is gone, rather than being left for `Child` to discover.
fn reap_orphans(handler: &mut Handler) {
    loop {
        let mut status: libc::c_int = 0;
        let pid = unsafe { libc::waitpid(-1, &mut status, libc::WNOHANG) };
        if pid <= 0 {
            break;
        }
        if pid == handler.pid {
            log!("handler (pid {pid}) exited");
            handler.alive = false;
        }
    }
}
