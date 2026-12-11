//! notifications: the polyglot shop's Rust service, on the heals Rust SDK.
//!
//! It sends order e-mails through an SMTP relay named in its config.
//! Background traffic queues one e-mail every 500 ms and a sender drains the
//! queue. A bad config push (a relay that doesn't exist) makes every send
//! fail and the queue grow; each failure is reported to the healer as a
//! crash signal (source "notifications-sender").
//!
//! Remedy: `revert_config` (level 2, reversible) puts the last known-good
//! config back; its undo re-applies the config it replaced.
//!
//! Fault switches:
//!
//! ```text
//! POST /fault/bad_config   push a config whose relay doesn't resolve
//! POST /fault/clear        back to the known-good config
//! ```
//!
//! Also `GET /healthz` and `GET /status`. The probe needs `HEALS_HEALER`;
//! with `HEALS_TLS_CERT`, `HEALS_TLS_KEY` and `HEALS_TLS_CA` it uses mutual
//! TLS, and `HEALS_HEALER_KEY` pins the healer's signing key.
//!
//! (The roadmap had notifications in TypeScript; there is no TypeScript SDK
//! yet, so it is Rust.)

use std::collections::VecDeque;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;

#[derive(Clone, Debug, PartialEq)]
struct Config {
    version: u32,
    relay: String,
}

const GOOD_RELAY: &str = "smtp-relay.mail.svc:2525";
const BAD_RELAY: &str = "smtp-relay.mail.svc.invalid:2525";

struct State {
    config: Config,
    known_good: Config,
    queue: VecDeque<u64>,
    next: u64,
    sent: u64,
    failed: u64,
}

type Shared = Arc<Mutex<State>>;

fn lock(s: &Shared) -> std::sync::MutexGuard<'_, State> {
    s.lock().unwrap_or_else(|p| p.into_inner())
}

/// Sends the e-mail at the head of the queue through the configured relay.
fn send_one(s: &Shared) -> Result<(), String> {
    let mut st = lock(s);
    if st.queue.is_empty() {
        return Ok(());
    }
    if st.config.relay != GOOD_RELAY {
        st.failed += 1;
        return Err(format!(
            "relay {}: name does not resolve (config v{})",
            st.config.relay, st.config.version
        ));
    }
    st.queue.pop_front();
    st.sent += 1;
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

fn status(s: &Shared, probe: &Option<Arc<heals::Probe>>) -> String {
    let st = lock(s);
    let link = probe
        .as_ref()
        .map_or_else(|| "off".to_string(), |p| p.status().state);
    let tls = probe.is_some() && std::env::var("HEALS_TLS_CERT").is_ok();
    serde_json::json!({
        "service": "notifications",
        "config_version": st.config.version,
        "relay": st.config.relay,
        "known_good_version": st.known_good.version,
        "queued": st.queue.len(),
        "sent": st.sent,
        "failed": st.failed,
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
    if let (Ok(cert), Ok(key), Ok(ca)) = (
        std::env::var("HEALS_TLS_CERT"),
        std::env::var("HEALS_TLS_KEY"),
        std::env::var("HEALS_TLS_CA"),
    ) {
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
    }));
    let probe = start_probe(&s);

    // Traffic: one order e-mail every 500 ms; the sender tries the head of
    // the queue every 500 ms and reports each failure.
    {
        let (s, probe) = (s.clone(), probe.clone());
        tokio::spawn(async move {
            let mut tick = tokio::time::interval(Duration::from_millis(500));
            loop {
                tick.tick().await;
                {
                    let mut st = lock(&s);
                    st.next += 1;
                    let id = st.next;
                    st.queue.push_back(id);
                }
                for _ in 0..4 {
                    if let Err(e) = send_one(&s) {
                        if let Some(p) = &probe {
                            let _ = p.crash("notifications-sender", "notifications", &e);
                        }
                        break;
                    }
                }
            }
        });
    }

    let listener = TcpListener::bind("0.0.0.0:8080").await?;
    println!("notifications on :8080");
    loop {
        let (mut sock, _) = listener.accept().await?;
        let (s, probe) = (s.clone(), probe.clone());
        tokio::spawn(async move {
            let mut buf = [0u8; 2048];
            let n = sock.read(&mut buf).await.unwrap_or(0);
            let req = String::from_utf8_lossy(&buf[..n]);
            let line = req.lines().next().unwrap_or("");
            let (code, body) = match line.split_whitespace().take(2).collect::<Vec<_>>()[..] {
                ["GET", "/healthz"] => ("200 OK", "\"ok\"".to_string()),
                ["GET", "/status"] => ("200 OK", status(&s, &probe)),
                ["POST", "/fault/bad_config"] => {
                    push_bad_config(&s);
                    ("200 OK", status(&s, &probe))
                }
                ["POST", "/fault/clear"] => {
                    {
                        let mut st = lock(&s);
                        st.config = st.known_good.clone();
                    }
                    println!("fault: cleared");
                    ("200 OK", status(&s, &probe))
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
