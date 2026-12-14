#![forbid(unsafe_code)]

use std::{
    env,
    io::{self, Read, Write},
    net::{SocketAddr, TcpStream},
    time::Duration,
};

use anyhow::{Context, Result, bail, ensure};
use bot_ipc::{
    invite::InviteResponse,
    landlock::{LandlockPolicy, confine},
    now_ms, read_credential, write_json_line,
};
use serde::Deserialize;
use serde_json::{Value, json};

const CREDENTIAL_NAME: &str = "tuwunel-admin-token";

const TOKEN_TTL_SECS: u64 = 24 * 60 * 60;
const TOKEN_LENGTH: u8 = 32;
const TOKEN_USES_ALLOWED: u8 = 1;
const MEDIA_RETENTION_SECS: u64 = 7 * 24 * 60 * 60;

const HTTP_CONNECT_TIMEOUT: Duration = Duration::from_secs(5);
const INVITE_HTTP_TIMEOUT: Duration = Duration::from_secs(10);
const PRUNE_HTTP_TIMEOUT: Duration = Duration::from_secs(540);
const MAX_HTTP_RESPONSE_BYTES: usize = 64 * 1024;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Subcommand {
    ServeInvite,
    PruneMedia,
}

#[derive(Deserialize)]
struct RegistrationTokenApiResponse {
    token: String,
}

/// Minimal synchronous HTTP/1.0 JSON POST client (no chunked framing, no TLS,
/// no async runtime) for calling Tuwunel's localhost admin API.
fn post_admin_json(
    api_addr: SocketAddr,
    admin_token: &str,
    path: &str,
    body: &Value,
    io_timeout: Duration,
) -> Result<Value> {
    let body_bytes = serde_json::to_vec(body).context("encode admin API request JSON")?;
    let mut stream = TcpStream::connect_timeout(&api_addr, HTTP_CONNECT_TIMEOUT)
        .with_context(|| format!("connect to Tuwunel admin API on {api_addr}"))?;
    stream.set_read_timeout(Some(io_timeout))?;
    stream.set_write_timeout(Some(io_timeout))?;

    let req_head = format!(
        "POST {path} HTTP/1.0\r\n\
         Host: {api_addr}\r\n\
         Authorization: Bearer {admin_token}\r\n\
         Content-Type: application/json\r\n\
         Content-Length: {}\r\n\r\n",
        body_bytes.len()
    );
    stream
        .write_all(req_head.as_bytes())
        .context("write HTTP request head")?;
    stream
        .write_all(&body_bytes)
        .context("write HTTP request body")?;
    stream.flush().context("flush HTTP request")?;

    let mut raw = Vec::new();
    stream
        .take((MAX_HTTP_RESPONSE_BYTES + 1) as u64)
        .read_to_end(&mut raw)
        .context("read HTTP response")?;
    ensure!(
        raw.len() <= MAX_HTTP_RESPONSE_BYTES,
        "Tuwunel admin API response exceeded size limit"
    );

    let split = raw
        .windows(4)
        .position(|w| w == b"\r\n\r\n")
        .context("malformed HTTP response (missing header separator)")?;
    let head = std::str::from_utf8(&raw[..split]).context("non-UTF-8 HTTP response headers")?;
    let status_code: u16 = head
        .lines()
        .next()
        .context("empty HTTP status line")?
        .split_whitespace()
        .nth(1)
        .context("missing HTTP status code")?
        .parse()
        .context("invalid HTTP status code")?;
    ensure!(
        (200..300).contains(&status_code),
        "Tuwunel admin API returned HTTP {status_code}"
    );

    serde_json::from_slice(&raw[split + 4..]).context("decode Tuwunel admin API JSON response")
}

fn create_registration_token(api_addr: SocketAddr, admin_token: &str) -> Result<(String, u64)> {
    let expiry_ms = now_ms().saturating_add(TOKEN_TTL_SECS * 1000);
    let payload = json!({
        "uses_allowed": TOKEN_USES_ALLOWED,
        "expiry_time": expiry_ms,
        "length": TOKEN_LENGTH,
    });
    let value = post_admin_json(
        api_addr,
        admin_token,
        "/_synapse/admin/v1/registration_tokens/new",
        &payload,
        INVITE_HTTP_TIMEOUT,
    )?;
    let parsed: RegistrationTokenApiResponse =
        serde_json::from_value(value).context("decode registration token response")?;
    ensure!(
        !parsed.token.is_empty(),
        "Tuwunel returned an empty registration token"
    );
    Ok((parsed.token, expiry_ms))
}

fn prune_expired_media(api_addr: SocketAddr, admin_token: &str) -> Result<u64> {
    let cutoff_ms = now_ms().saturating_sub(MEDIA_RETENTION_SECS * 1000);
    let path = format!(
        "/_synapse/admin/v1/media/delete?before_ts={cutoff_ms}&keep_profiles=true"
    );
    let json = post_admin_json(api_addr, admin_token, &path, &json!({}), PRUNE_HTTP_TIMEOUT)?;
    json.get("total")
        .and_then(Value::as_u64)
        .context("invalid media pruning response (missing non-negative integer 'total')")
}

fn handle_invite(writer: &mut impl Write, api_addr: SocketAddr, admin_token: &str) {
    let response = match create_registration_token(api_addr, admin_token) {
        Ok((token, expiry_ms)) => InviteResponse::Ok { token, expiry_ms },
        Err(error) => {
            // Never log the admin token or returned registration token.
            eprintln!("tuwunel_admin event=upstream_failed error={error:#}");
            InviteResponse::Error
        }
    };
    let _ = write_json_line(writer, &response);
}

fn main() -> Result<()> {
    let args: Vec<String> = env::args().skip(1).collect();
    let subcommand = match args.as_slice() {
        [cmd] if cmd == "serve-invite" => Subcommand::ServeInvite,
        [cmd] if cmd == "prune-media" => Subcommand::PruneMedia,
        [flag] if flag == "--help" || flag == "-h" => {
            println!("Usage: tuwunel-admin <serve-invite|prune-media>");
            return Ok(());
        }
        _ => bail!("usage: tuwunel-admin <serve-invite|prune-media>"),
    };

    let api_addr: SocketAddr = env::var("TUWUNEL_ADMIN_API_ADDR")
        .context("TUWUNEL_ADMIN_API_ADDR is not set")?
        .parse()
        .context("invalid TUWUNEL_ADMIN_API_ADDR (must be IP:port)")?;
    let admin_token = read_credential(CREDENTIAL_NAME)?;

    confine(&LandlockPolicy {
        connect_tcp_ports: vec![api_addr.port()],
        ..Default::default()
    })?;

    match subcommand {
        Subcommand::ServeInvite => {
            handle_invite(&mut io::stdout().lock(), api_addr, &admin_token);
            Ok(())
        }
        Subcommand::PruneMedia => {
            let total = prune_expired_media(api_addr, &admin_token)?;
            println!("Deleted {total} expired local media items (current avatars retained)");
            Ok(())
        }
    }
}

#[cfg(test)]
mod tests {
    use std::{
        io::{BufRead, BufReader},
        net::TcpListener,
        sync::{
            Arc,
            atomic::{AtomicUsize, Ordering},
        },
        thread,
    };

    use super::*;

    fn start_mock_tuwunel(expected_token: &'static str) -> (SocketAddr, Arc<AtomicUsize>) {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let hits = Arc::new(AtomicUsize::new(0));
        let hits_bg = hits.clone();
        thread::spawn(move || {
            for incoming in listener.incoming() {
                let Ok(stream) = incoming else { break };
                let mut reader = BufReader::new(stream);
                let mut req_line = String::new();
                if reader.read_line(&mut req_line).unwrap_or(0) == 0 {
                    continue;
                }
                let mut auth_ok = false;
                let mut content_len = 0usize;
                loop {
                    let mut line = String::new();
                    if reader.read_line(&mut line).unwrap_or(0) == 0 || line == "\r\n" {
                        break;
                    }
                    if let Some((k, v)) = line.split_once(':') {
                        if k.eq_ignore_ascii_case("authorization") {
                            auth_ok = v.trim() == format!("Bearer {expected_token}");
                        }
                        if k.eq_ignore_ascii_case("content-length") {
                            content_len = v.trim().parse().unwrap_or(0);
                        }
                    }
                }
                let mut body = vec![0u8; content_len];
                let _ = reader.read_exact(&mut body);
                let n = hits_bg.fetch_add(1, Ordering::SeqCst) + 1;
                let (status, resp_body) = if !auth_ok {
                    (403, r#"{"errcode":"M_FORBIDDEN"}"#.to_owned())
                } else if req_line.starts_with("POST /_synapse/admin/v1/registration_tokens/new ") {
                    (200, format!(r#"{{"token":"tok-{n}"}}"#))
                } else if req_line.starts_with("POST /_synapse/admin/v1/media/delete?before_ts=")
                    && req_line.contains("&keep_profiles=true ")
                {
                    (200, r#"{"total":42}"#.to_owned())
                } else {
                    (404, r#"{"errcode":"M_NOT_FOUND"}"#.to_owned())
                };
                let _ = write!(
                    reader.get_mut(),
                    "HTTP/1.0 {status} Test\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{resp_body}",
                    resp_body.len()
                );
            }
        });
        (addr, hits)
    }

    #[test]
    fn issues_tokens_and_prunes_media() {
        let (api_addr, hits) = start_mock_tuwunel("admin-secret");
        let mut out = Vec::new();
        handle_invite(&mut out, api_addr, "admin-secret");
        let resp: InviteResponse = serde_json::from_slice(&out).unwrap();

        assert!(matches!(resp, InviteResponse::Ok { token, .. } if token == "tok-1"));
        assert_eq!(hits.load(Ordering::SeqCst), 1);

        assert_eq!(prune_expired_media(api_addr, "admin-secret").unwrap(), 42);
    }
}
