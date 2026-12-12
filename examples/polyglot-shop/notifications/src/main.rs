//! notifications: the polyglot shop's Rust service, on the heals Rust SDK.
//!
//! It sends order confirmations through an SMTP relay named in its config.
//! `POST /notify {"order_id": "..."}` queues one (202), or answers 503 when
//! the queue holds 8 already: checkout then leaves the confirmation pending,
//! and the order still succeeds. A sender drains the queue every 100 ms.
//!
//! A bad config push (a relay that doesn't resolve) makes every send fail.
//! The sender retries the head every 500 ms; once sends have failed for 3 s
//! in a row, each failure is reported to the healer as a crash signal (source
//! "notifications-sender"). Until then nothing is reported, as a real sender
//! rides out a short relay blip.
//!
//! Remedy: `revert_config` (level 2, reversible) puts the last known-good
//! config back; its undo re-applies the config it replaced.
//!
//! Modes: notifications has no downstream. In the shop flow checkout sends it
//! confirmations (`TRAFFIC=off`); standalone (`TRAFFIC` unset) it queues one
//! of its own every 500 ms.
//!
//! ```text
//! POST /fault/bad_config   push a config whose relay doesn't resolve
//! POST /fault/clear        back to the known-good config
//! ```
//!
//! Also `GET /healthz` and `GET /status`. The probe needs `HEALS_HEALER`;
//! with `HEALS_TLS_CERT`, `HEALS_TLS_KEY` and `HEALS_TLS_CA` it uses mutual
//! TLS (all three, or none), and `HEALS_HEALER_KEY` pins the healer's
//! signing key.
//!
//! It listens on `LISTEN_ADDR` (host:port), by default `127.0.0.1:8080`: run
//! outside a cluster, the fault switches are for this machine only. The
//! cluster's manifests set `LISTEN_ADDR=:8080`. A request must arrive within
//! 5 s, and at most 64 connections are served at once.
//!
//! (The roadmap had notifications in TypeScript; there is no TypeScript SDK
//! yet, so it is Rust.)

use std::collections::VecDeque;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;
use tokio::sync::Semaphore;

const READ_TIMEOUT: Duration = Duration::from_secs(5);
const MAX_CONNECTIONS: usize = 64;

#[derive(Clone, Debug, PartialEq)]
struct Config {
    version: u32,
    relay: String,
}

const GOOD_RELAY: &str = "smtp-relay.mail.svc:2525";
const BAD_RELAY: &str = "smtp-relay.mail.svc.invalid:2525";
const QUEUE_CAP: usize = 8;
const REPORT_AFTER: Duration = Duration::from_secs(3);
const RETRY_EVERY: Duration = Duration::from_millis(500);

struct State {
    config: Config,
    known_good: Config,
    queue: VecDeque<String>,
    next: u64,
    sent: u64,
    failed: u64,
    refused: u64,
    failing_since: Option<Instant>,
    last_try: Option<Instant>,
}

type Shared = Arc<Mutex<State>>;

fn lock(s: &Shared) -> std::sync::MutexGuard<'_, State> {
    s.lock().unwrap_or_else(|p| p.into_inner())
}

/// Sends what it can from the head of the queue. An error once sends have
/// been failing for `REPORT_AFTER`.
fn send_some(s: &Shared) -> Result<(), String> {
    let mut st = lock(s);
    let now = Instant::now();
    if st.failing_since.is_some() && st.last_try.is_some_and(|t| now - t < RETRY_EVERY) {
        return Ok(());
    }
    while !st.queue.is_empty() {
        st.last_try = Some(now);
        if st.config.relay != GOOD_RELAY {
            st.failed += 1;
            let since = *st.failing_since.get_or_insert(now);
            if now - since < REPORT_AFTER {
                return Ok(());
            }
            return Err(format!(
                "relay {}: name does not resolve (config v{}, failing for {} s)",
                st.config.relay,
                st.config.version,
                (now - since).as_secs()
            ));
        }
        st.queue.pop_front();
        st.sent += 1;
        st.failing_since = None;
    }
    Ok(())
}

fn push_bad_config(s: &Shared) {
    let mut st = lock(s);
    let version = st.config.version + 1;
    st.config = Config {
        version,
        relay: BAD_RELAY.into(),
    };
    println!("fault: config v{version} pushed with relay {BAD_RELAY}");
}

/// Queues a confirmation; false when the queue is full.
fn enqueue(s: &Shared, id: String) -> bool {
    let mut st = lock(s);
    if st.queue.len() >= QUEUE_CAP {
        st.refused += 1;
        return false;
    }
    st.queue.push_back(id);
    true
}

fn status(s: &Shared, probe: &Option<Arc<heals::Probe>>, standalone: bool) -> String {
    let st = lock(s);
    let link = probe
        .as_ref()
        .map_or_else(|| "off".to_string(), |p| p.status().state);
    let tls = probe.is_some() && tls_files().is_some();
    serde_json::json!({
        "service": "notifications",
        "mode": if standalone { "standalone" } else { "flow" },
        "config_version": st.config.version,
        "relay": st.config.relay,
        "known_good_version": st.known_good.version,
        "queued": st.queue.len(),
        "sent": st.sent,
        "failed_sends": st.failed,
        "refused_full": st.refused,
        "heals_link": link,
        "tls": tls,
    })
    .to_string()
}

fn start_probe(s: &Shared) -> Option<Arc<heals::Probe>> {
    let healer = std::env::var("HEALS_HEALER").ok()?;
    let mut cfg = heals::Config::new("notifications", healer);
    if let Ok(key) = std::env::var("HEALS_HEALER_KEY") {
        cfg.healer_keys = vec![key.into()];
    }
    if let Some((cert, key, ca)) = tls_files() {
        cfg.tls = Some(heals::client_tls(cert, key, ca).expect("heals TLS files"));
    }
    let probe = heals::Probe::new(cfg).expect("heals config");
    let (apply_s, undo_s) = (s.clone(), s.clone());
    probe
        .remedy(
            heals::Remedy::new(
                "revert_config",
                "Put the last known-good notifications config back.",
            )
            .level(2)
            .apply(move |_| {
                let s = apply_s.clone();
                async move {
                    let mut st = lock(&s);
                    let replaced = st.config.clone();
                    st.config = st.known_good.clone();
                    println!(
                        "heals: config v{} reverted to known-good v{}",
                        replaced.version, st.config.version
                    );
                    Ok(heals::undo(replaced))
                }
            })
            .rollback(move |undo| {
                let s = undo_s.clone();
                async move {
                    let cfg = undo.downcast_ref::<Config>().ok_or("bad undo")?.clone();
                    println!("heals: config v{} re-applied (undo)", cfg.version);
                    lock(&s).config = cfg;
                    Ok(())
                }
            }),
        )
        .expect("remedy");
    probe.start();
    Some(Arc::new(probe))
}

/// The TLS files, when all three are set. Part of a TLS setting is a
/// mistake, never a reason for plaintext: it stops the service.
fn tls_files() -> Option<(String, String, String)> {
    let vars = ["HEALS_TLS_CERT", "HEALS_TLS_KEY", "HEALS_TLS_CA"].map(|k| std::env::var(k).ok());
    match vars {
        [Some(cert), Some(key), Some(ca)] => Some((cert, key, ca)),
        [None, None, None] => None,
        _ => {
            eprintln!("notifications: set HEALS_TLS_CERT, HEALS_TLS_KEY and HEALS_TLS_CA together");
            std::process::exit(2)
        }
    }
}

/// LISTEN_ADDR as host:port; loopback when unset. An empty host is every
/// interface (":8080").
fn listen_addr(value: Option<&str>) -> Result<String, String> {
    match value {
        None | Some("") => Ok("127.0.0.1:8080".into()),
        Some(v) => match v.rsplit_once(':') {
            Some((host, port)) if port.parse::<u16>().is_ok() => Ok(if host.is_empty() {
                format!("0.0.0.0:{port}")
            } else {
                v.to_string()
            }),
            _ => Err(format!(
                "LISTEN_ADDR {v:?} is not host:port (\":8080\" for every interface)"
            )),
        },
    }
}

fn order_id(req: &str) -> Option<String> {
    let body = req.split("\r\n\r\n").nth(1)?;
    let v: serde_json::Value = serde_json::from_str(body.trim_end_matches('\0')).ok()?;
    v.get("order_id")?.as_str().map(str::to_string)
}

#[tokio::main]
async fn main() -> std::io::Result<()> {
    let good = Config {
        version: 1,
        relay: GOOD_RELAY.into(),
    };
    let s: Shared = Arc::new(Mutex::new(State {
        config: good.clone(),
        known_good: good,
        queue: VecDeque::new(),
        next: 0,
        sent: 0,
        failed: 0,
        refused: 0,
        failing_since: None,
        last_try: None,
    }));
    let probe = start_probe(&s);
    let standalone = std::env::var("TRAFFIC").as_deref() != Ok("off");

    // The sender: every 100 ms; failures past REPORT_AFTER are reported.
    {
        let (s, probe) = (s.clone(), probe.clone());
        tokio::spawn(async move {
            let mut tick = tokio::time::interval(Duration::from_millis(100));
            loop {
                tick.tick().await;
                if let Err(e) = send_some(&s)
                    && let Some(p) = &probe
                {
                    let _ = p.crash("notifications-sender", "notifications", &e);
                }
            }
        });
    }
    // Standalone traffic: one confirmation of its own every 500 ms.
    if standalone {
        let s = s.clone();
        tokio::spawn(async move {
            let mut tick = tokio::time::interval(Duration::from_millis(500));
            loop {
                tick.tick().await;
                let id = {
                    let mut st = lock(&s);
                    st.next += 1;
                    format!("nt_{}", st.next)
                };
                enqueue(&s, id);
            }
        });
    }

    let addr = listen_addr(std::env::var("LISTEN_ADDR").ok().as_deref())
        .map_err(|e| std::io::Error::new(std::io::ErrorKind::InvalidInput, e))?;
    let listener = TcpListener::bind(&addr).await?;
    println!("notifications on {addr}");
    let slots = Arc::new(Semaphore::new(MAX_CONNECTIONS));
    loop {
        // An accept error (out of file descriptors, a connection reset
        // before it was accepted) ends that connection, not the service.
        let mut sock = match listener.accept().await {
            Ok((sock, _)) => sock,
            Err(e) => {
                eprintln!("notifications: accept: {e}");
                tokio::time::sleep(Duration::from_millis(100)).await;
                continue;
            }
        };
        // Past MAX_CONNECTIONS a connection is closed at once.
        let Ok(slot) = slots.clone().try_acquire_owned() else {
            continue;
        };
        let (s, probe) = (s.clone(), probe.clone());
        tokio::spawn(async move {
            let _slot = slot;
            let mut buf = [0u8; 4096];
            let n = match tokio::time::timeout(READ_TIMEOUT, sock.read(&mut buf)).await {
                Ok(Ok(n)) => n,
                _ => return,
            };
            let req = String::from_utf8_lossy(&buf[..n]).to_string();
            let line = req.lines().next().unwrap_or("");
            let (code, body) = match line.split_whitespace().take(2).collect::<Vec<_>>()[..] {
                ["GET", "/healthz"] => ("200 OK", "\"ok\"".to_string()),
                ["GET", "/status"] => ("200 OK", status(&s, &probe, standalone)),
                ["POST", "/notify"] => match order_id(&req) {
                    Some(id) if enqueue(&s, id.clone()) => {
                        ("202 Accepted", "{\"status\":\"queued\"}".into())
                    }
                    Some(_) => (
                        "503 Service Unavailable",
                        "{\"error\":\"confirmation queue full\"}".into(),
                    ),
                    None => ("400 Bad Request", "{\"error\":\"need order_id\"}".into()),
                },
                ["POST", "/fault/bad_config"] => {
                    push_bad_config(&s);
                    ("200 OK", status(&s, &probe, standalone))
                }
                ["POST", "/fault/clear"] => {
                    {
                        let mut st = lock(&s);
                        st.config = st.known_good.clone();
                    }
                    println!("fault: cleared");
                    ("200 OK", status(&s, &probe, standalone))
                }
                _ => ("404 Not Found", "\"not found\"".to_string()),
            };
            let resp = format!(
                "HTTP/1.1 {code}\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{body}\n",
                body.len() + 1
            );
            let _ = sock.write_all(resp.as_bytes()).await;
        });
    }
}
