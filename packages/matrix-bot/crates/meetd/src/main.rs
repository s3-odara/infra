mod call;
mod livekit;

use std::{
    convert::Infallible,
    env, io,
    net::SocketAddr,
    os::{fd::FromRawFd, unix::net::UnixListener as StdUnixListener},
    path::PathBuf,
    sync::Arc,
    time::Duration,
};

use anyhow::{Context, Result, ensure};
use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use bot_ipc::{
    async_io::{read_json_line_async, write_json_line_async},
    landlock::{LandlockPolicy, confine},
    meet::{
        CloseCallResponse, CreateCallResponse, MEET_CONTROL_MAX_REQUEST_BYTES, MeetControlError,
        MeetControlRequest, NameError, is_valid_room_id, validate_call_name,
        validate_participant_name,
    },
    read_credential,
};
use call::{CallService, TokenError};
use http::{Method, Request, Response, StatusCode, header};
use http_body_util::{BodyExt, Full, Limited};
use hyper::{
    body::{Bytes, Incoming},
    server::conn::http1,
    service::service_fn,
};
use hyper_util::rt::{TokioIo, TokioTimer};
use livekit::LiveKitClient;
use serde::Deserialize;
use serde_json::json;
use tokio::{
    io::BufReader,
    net::{TcpListener, UnixListener, UnixStream},
    sync::{Semaphore, watch},
    task::JoinSet,
};

const CREDENTIAL_NAME: &str = "livekit-api-secret";

const MAX_HTTP_BODY_BYTES: usize = 4096;
const MAX_CONCURRENT_HTTP_CONNS: usize = 64;
const HEADER_READ_TIMEOUT: Duration = Duration::from_secs(10);
const HTTP_REQUEST_TIMEOUT: Duration = Duration::from_secs(15);
const HTTP_CONN_TIMEOUT: Duration = Duration::from_secs(30);
const CONTROL_IPC_TIMEOUT: Duration = Duration::from_secs(15);
const SHUTDOWN_DRAIN_TIMEOUT: Duration = Duration::from_secs(5);

pub(crate) fn random_url_safe(num_bytes: usize) -> Result<String> {
    let mut buf = vec![0u8; num_bytes];
    getrandom::fill(&mut buf).context("generate random bytes")?;
    Ok(URL_SAFE_NO_PAD.encode(buf))
}

#[derive(Deserialize)]
struct TokenRequest {
    name: String,
}

#[derive(Debug, PartialEq, Eq)]
enum Route<'a> {
    RoomInfo(&'a str),
    IssueToken(&'a str),
    NotFound,
}

fn match_route(path: &str) -> Route<'_> {
    let Some(rest) = path.strip_prefix("/api/rooms/") else {
        return Route::NotFound;
    };
    let segments: Vec<&str> = rest.split('/').collect();
    match segments.as_slice() {
        [room_id] if is_valid_room_id(room_id) => Route::RoomInfo(room_id),
        [room_id, "token"] if is_valid_room_id(room_id) => Route::IssueToken(room_id),
        _ => Route::NotFound,
    }
}

async fn handle_http_request(
    req: Request<Incoming>,
    calls: CallService,
) -> Response<Full<Bytes>> {
    match tokio::time::timeout(HTTP_REQUEST_TIMEOUT, handle_http_inner(req, calls)).await {
        Ok(resp) => resp,
        Err(_) => error_response(StatusCode::REQUEST_TIMEOUT, "Request timed out"),
    }
}

async fn handle_http_inner(req: Request<Incoming>, calls: CallService) -> Response<Full<Bytes>> {
    let path = req.uri().path().to_owned();
    let method = req.method().clone();

    match (&method, match_route(&path)) {
        (&Method::GET, Route::RoomInfo(room_id)) => match calls.room_info(room_id) {
            Some(name) => json_response(StatusCode::OK, &json!({ "name": name })),
            None => error_response(StatusCode::NOT_FOUND, "Room not found or closed"),
        },
        (&Method::POST, Route::IssueToken(room_id)) => {
            let collected = match Limited::new(req.into_body(), MAX_HTTP_BODY_BYTES)
                .collect()
                .await
            {
                Ok(collected) => collected,
                Err(_) => {
                    return error_response(StatusCode::PAYLOAD_TOO_LARGE, "Request body too large");
                }
            };
            let body: TokenRequest = match serde_json::from_slice(&collected.to_bytes()) {
                Ok(body) => body,
                Err(_) => return error_response(StatusCode::BAD_REQUEST, "Invalid JSON body"),
            };
            let display_name = match validate_participant_name(&body.name) {
                Ok(name) => name,
                Err(NameError::Empty) => {
                    return error_response(StatusCode::BAD_REQUEST, "Display name is required");
                }
                Err(NameError::Invalid) => {
                    return error_response(
                        StatusCode::BAD_REQUEST,
                        "Display name must be 64 characters or fewer without control characters",
                    );
                }
            };
            match calls.issue_join_token(room_id, display_name) {
                Ok(issued) => json_response(
                    StatusCode::OK,
                    &json!({
                        "serverUrl": issued.server_url,
                        "token": issued.token,
                        "roomName": issued.room_name,
                    }),
                ),
                Err(TokenError::NotFound) => {
                    error_response(StatusCode::NOT_FOUND, "Room not found or closed")
                }
                Err(TokenError::Backend(error)) => {
                    eprintln!("meetd failed to issue LiveKit join token: {error:#}");
                    error_response(StatusCode::BAD_GATEWAY, "Failed to prepare call room")
                }
            }
        }
        (_, Route::RoomInfo(_) | Route::IssueToken(_)) => {
            error_response(StatusCode::METHOD_NOT_ALLOWED, "Method not allowed")
        }
        (_, Route::NotFound) => error_response(StatusCode::NOT_FOUND, "Not found"),
    }
}

fn error_response(status: StatusCode, message: &str) -> Response<Full<Bytes>> {
    json_response(status, &json!({ "error": message }))
}

fn json_response(status: StatusCode, value: &serde_json::Value) -> Response<Full<Bytes>> {
    let body = serde_json::to_vec(value).unwrap_or_else(|_| b"{}".to_vec());
    Response::builder()
        .status(status)
        .header(header::CONTENT_TYPE, "application/json")
        .header(header::CACHE_CONTROL, "no-store")
        .body(Full::new(Bytes::from(body)))
        .expect("build static JSON response")
}

/// Adopt a single systemd socket-activated Unix listener (FD 3).
fn systemd_unix_listener() -> Result<StdUnixListener> {
    let pid: u32 = env::var("LISTEN_PID")
        .context("LISTEN_PID is not set (expected systemd socket activation)")?
        .parse()
        .context("invalid LISTEN_PID")?;
    ensure!(
        pid == std::process::id(),
        "LISTEN_PID ({pid}) does not match current PID ({})",
        std::process::id()
    );
    let fds: usize = env::var("LISTEN_FDS")
        .context("LISTEN_FDS is not set")?
        .parse()
        .context("invalid LISTEN_FDS")?;
    ensure!(fds == 1, "expected exactly 1 LISTEN_FDS, got {fds}");

    const SD_LISTEN_FDS_START: i32 = 3;
    // SAFETY: Setting FD_CLOEXEC on systemd's inherited listening socket FD 3.
    let rc = unsafe { libc::fcntl(SD_LISTEN_FDS_START, libc::F_SETFD, libc::FD_CLOEXEC) };
    if rc < 0 {
        return Err(io::Error::last_os_error()).context("set FD_CLOEXEC on LISTEN_FDS socket");
    }
    // SAFETY: systemd guarantees FD 3 is an open listening socket owned by this process.
    Ok(unsafe { StdUnixListener::from_raw_fd(SD_LISTEN_FDS_START) })
}

async fn serve_http(
    listener: TcpListener,
    calls: CallService,
    mut shutdown: watch::Receiver<bool>,
) {
    let permits = Arc::new(Semaphore::new(MAX_CONCURRENT_HTTP_CONNS));
    let mut connections = JoinSet::new();

    loop {
        tokio::select! {
            accept = listener.accept() => {
                let (stream, _) = match accept {
                    Ok(conn) => conn,
                    Err(error) => {
                        eprintln!("meetd HTTP accept failed: {error}");
                        continue;
                    }
                };
                let Ok(permit) = permits.clone().try_acquire_owned() else {
                    eprintln!("meetd HTTP connection limit reached");
                    continue;
                };
                let calls = calls.clone();
                connections.spawn(async move {
                    let _permit = permit;
                    let io = TokioIo::new(stream);
                    let service = service_fn(move |req| {
                        let calls = calls.clone();
                        async move { Ok::<_, Infallible>(handle_http_request(req, calls).await) }
                    });
                    let conn = http1::Builder::new()
                        .timer(TokioTimer::new())
                        .header_read_timeout(HEADER_READ_TIMEOUT)
                        .keep_alive(false)
                        .serve_connection(io, service);
                    if let Ok(Err(error)) = tokio::time::timeout(HTTP_CONN_TIMEOUT, conn).await {
                        eprintln!("meetd HTTP connection error: {error}");
                    }
                });
            }
            Some(_) = connections.join_next(), if !connections.is_empty() => {}
            _ = shutdown.changed() => {
                if *shutdown.borrow() {
                    break;
                }
            }
        }
    }

    let _ = tokio::time::timeout(SHUTDOWN_DRAIN_TIMEOUT, async {
        while connections.join_next().await.is_some() {}
    })
    .await;
    connections.abort_all();
}

async fn serve_control(
    listener: UnixListener,
    calls: CallService,
    mut shutdown: watch::Receiver<bool>,
) {
    // Handle control IPC serially: the socket is 0600 matrix-bot:matrix-bot and
    // only invoked by manual admin commands, which also prevents concurrent
    // CreateCall races against MAX_ACTIVE_CALLS without an extra lock.
    loop {
        tokio::select! {
            accept = listener.accept() => match accept {
                Ok((stream, _)) => {
                    let _ = tokio::time::timeout(
                        CONTROL_IPC_TIMEOUT,
                        handle_control_client(stream, calls.clone()),
                    )
                    .await;
                }
                Err(error) => eprintln!("meetd control accept failed: {error}"),
            },
            _ = shutdown.changed() => {
                if *shutdown.borrow() {
                    break;
                }
            }
        }
    }
}

async fn handle_control_client(stream: UnixStream, calls: CallService) {
    let (read_half, mut write_half) = stream.into_split();
    let mut reader = BufReader::new(read_half);
    match read_json_line_async::<MeetControlRequest>(
        &mut reader,
        MEET_CONTROL_MAX_REQUEST_BYTES,
    )
    .await
    {
        Ok(MeetControlRequest::CreateCall { name }) => {
            let response: CreateCallResponse = match validate_call_name(&name) {
                Ok(valid_name) => match calls.create(valid_name).await {
                    Ok(created) => Ok(created),
                    Err(error) => {
                        eprintln!("meetd create call failed: {error:#}");
                        Err(MeetControlError)
                    }
                },
                Err(_) => Err(MeetControlError),
            };
            let _ = write_json_line_async(&mut write_half, &response).await;
        }
        Ok(MeetControlRequest::CloseCall { room_id }) => {
            let response: CloseCallResponse = if !is_valid_room_id(&room_id) {
                Err(MeetControlError)
            } else {
                match calls.close(&room_id).await {
                    Ok(closed) => Ok(closed),
                    Err(error) => {
                        eprintln!("meetd close call failed: {error:#}");
                        Err(MeetControlError)
                    }
                }
            };
            let _ = write_json_line_async(&mut write_half, &response).await;
        }
        Err(_) => {
            let response: Result<(), MeetControlError> = Err(MeetControlError);
            let _ = write_json_line_async(&mut write_half, &response).await;
        }
    }
}

fn main() -> Result<()> {
    let listen_addr: SocketAddr = env::var("MEET_LISTEN_ADDR")
        .context("MEET_LISTEN_ADDR is not set")?
        .parse()
        .context("invalid MEET_LISTEN_ADDR")?;
    let livekit_api_addr: SocketAddr = env::var("LIVEKIT_API_ADDR")
        .context("LIVEKIT_API_ADDR is not set")?
        .parse()
        .context("invalid LIVEKIT_API_ADDR (must be IP:port)")?;
    let livekit_ws_url = env::var("LIVEKIT_WS_URL").context("LIVEKIT_WS_URL is not set")?;
    let livekit_api_key = env::var("LIVEKIT_API_KEY").context("LIVEKIT_API_KEY is not set")?;
    let livekit_api_secret = read_credential(CREDENTIAL_NAME)?;
    let state_dir = PathBuf::from(
        env::var("STATE_DIRECTORY").context("STATE_DIRECTORY is not set")?,
    );

    std::fs::create_dir_all(&state_dir)
        .with_context(|| format!("ensure state directory {}", state_dir.display()))?;

    let control_listener = systemd_unix_listener()?;
    control_listener.set_nonblocking(true)?;

    // Pure Rust binary with no C/SQLite dependencies: only state_dir rw and
    // LiveKit/HTTP TCP ports are required after confinement.
    confine(&LandlockPolicy {
        rw_dirs: vec![state_dir.clone()],
        connect_tcp_ports: vec![livekit_api_addr.port()],
        bind_tcp_port: Some(listen_addr.port()),
        ..Default::default()
    })?;

    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .context("build Tokio runtime")?;

    runtime.block_on(async move {
        let livekit = LiveKitClient::new(
            livekit_api_addr,
            livekit_ws_url,
            livekit_api_key,
            livekit_api_secret,
        );
        let calls = CallService::load(livekit, state_dir.join("managed-meet-calls.json"))?;

        let http_listener = TcpListener::bind(listen_addr)
            .await
            .with_context(|| format!("bind meetd HTTP on {listen_addr}"))?;
        let control_listener = UnixListener::from_std(control_listener)
            .context("adopt meetd control UnixListener")?;
        eprintln!("meetd event=listening addr={listen_addr}");

        let (shutdown_tx, shutdown_rx) = watch::channel(false);
        let reconcile = tokio::spawn(calls.clone().reconcile_loop(shutdown_rx.clone()));
        let http_task = tokio::spawn(serve_http(
            http_listener,
            calls.clone(),
            shutdown_rx.clone(),
        ));
        let control_task = tokio::spawn(serve_control(control_listener, calls, shutdown_rx));
        let mut terminate =
            tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())
                .context("install SIGTERM handler")?;

        let sig = tokio::select! {
            _ = tokio::signal::ctrl_c() => "SIGINT",
            _ = terminate.recv() => "SIGTERM",
        };
        eprintln!("meetd event=shutdown signal={sig}");
        let _ = shutdown_tx.send(true);
        let _ = tokio::join!(http_task, control_task, reconcile);
        Ok(())
    })
}

#[cfg(test)]
mod tests {
    use bot_ipc::{
        async_io::send_json_rpc,
        meet::{ClosedCall, MEET_CONTROL_MAX_RESPONSE_BYTES},
        now_secs,
        test_support::TestDir,
    };
    use serde::de::DeserializeOwned;
    use tokio::{
        io::{AsyncReadExt, AsyncWriteExt},
        sync::Mutex,
    };

    use super::*;

    async fn start_mock_livekit() -> (SocketAddr, Arc<Mutex<Vec<(String, serde_json::Value)>>>) {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let recorded = Arc::new(Mutex::new(Vec::new()));
        let recorded_bg = recorded.clone();
        tokio::spawn(async move {
            while let Ok((stream, _)) = listener.accept().await {
                let recorded = recorded_bg.clone();
                tokio::spawn(async move {
                    let io = TokioIo::new(stream);
                    let service = service_fn(move |req: Request<Incoming>| {
                        let recorded = recorded.clone();
                        async move {
                            let path = req.uri().path().to_owned();
                            let bytes = req.into_body().collect().await.unwrap().to_bytes();
                            let body: serde_json::Value =
                                serde_json::from_slice(&bytes).unwrap_or(serde_json::Value::Null);
                            recorded.lock().await.push((path, body));
                            Ok::<_, Infallible>(
                                Response::builder()
                                    .status(StatusCode::OK)
                                    .header(header::CONTENT_TYPE, "application/json")
                                    .body(Full::new(Bytes::from_static(b"{}")))
                                    .unwrap(),
                            )
                        }
                    });
                    let _ = http1::Builder::new().serve_connection(io, service).await;
                });
            }
        });
        (addr, recorded)
    }

    async fn http_request(
        addr: SocketAddr,
        method: &str,
        path: &str,
        body: Option<&str>,
    ) -> (u16, String) {
        let mut stream = tokio::net::TcpStream::connect(addr).await.unwrap();
        let body = body.unwrap_or("");
        let req = format!(
            "{method} {path} HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
            body.len()
        );
        stream.write_all(req.as_bytes()).await.unwrap();
        let mut raw = Vec::new();
        stream.read_to_end(&mut raw).await.unwrap();
        let text = String::from_utf8(raw).unwrap();
        let (head, resp_body) = text.split_once("\r\n\r\n").unwrap();
        let status: u16 = head
            .lines()
            .next()
            .unwrap()
            .split_whitespace()
            .nth(1)
            .unwrap()
            .parse()
            .unwrap();
        (status, resp_body.to_owned())
    }

    async fn control_rpc<Resp: DeserializeOwned>(
        sock: &std::path::Path,
        req: &MeetControlRequest,
    ) -> Resp {
        send_json_rpc(sock, req, MEET_CONTROL_MAX_RESPONSE_BYTES, Duration::from_secs(5))
            .await
            .unwrap()
    }

    #[tokio::test]
    async fn full_meetd_http_and_control_lifecycle() {
        let (lk_addr, lk_requests) = start_mock_livekit().await;
        let dir = TestDir::new("meetd-test");
        let livekit = LiveKitClient::new(
            lk_addr,
            "wss://rtc.matrix.odarah.org".to_owned(),
            "tuwunel".to_owned(),
            "integration-test-secret".to_owned(),
        );
        let calls = CallService::load(livekit, dir.path().join("calls.json")).unwrap();

        let expired_id = "ZyXwVuTsRqPoNmLkJiHgFe";
        calls
            .insert_for_test(expired_id, "Old", now_secs().saturating_sub(13 * 3600))
            .unwrap();

        let http_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let http_addr = http_listener.local_addr().unwrap();
        let ctrl_sock = dir.path().join("control.sock");
        let ctrl_listener = UnixListener::bind(&ctrl_sock).unwrap();

        let (shutdown_tx, shutdown_rx) = watch::channel(false);
        let http_task = tokio::spawn(serve_http(http_listener, calls.clone(), shutdown_rx.clone()));
        let ctrl_task = tokio::spawn(serve_control(ctrl_listener, calls.clone(), shutdown_rx));

        // 1. Create call via control socket
        let created = control_rpc::<CreateCallResponse>(
            &ctrl_sock,
            &MeetControlRequest::CreateCall {
                name: "Weekly".to_owned(),
            },
        )
        .await
        .expect("expected Ok(CreatedCall)");
        let room_id = created.room_id;
        assert!(is_valid_room_id(&room_id));
        assert!(created.expires_at_secs > now_secs());

        // 2. Query room info & issue token via HTTP
        let (status, body) = http_request(http_addr, "GET", &format!("/api/rooms/{room_id}"), None).await;
        assert_eq!(status, 200);
        assert_eq!(serde_json::from_str::<serde_json::Value>(&body).unwrap()["name"], "Weekly");

        let (status, body) = http_request(
            http_addr,
            "POST",
            &format!("/api/rooms/{room_id}/token"),
            Some(r#"{"name":"  Alice  "}"#),
        )
        .await;
        assert_eq!(status, 200);
        let parsed: serde_json::Value = serde_json::from_str(&body).unwrap();
        assert_eq!(parsed["serverUrl"], "wss://rtc.matrix.odarah.org");
        assert_eq!(parsed["roomName"], "Weekly");
        let jwt_parts: Vec<&str> = parsed["token"].as_str().unwrap().split('.').collect();
        assert_eq!(jwt_parts.len(), 3);
        let claims: serde_json::Value =
            serde_json::from_slice(&URL_SAFE_NO_PAD.decode(jwt_parts[1]).unwrap()).unwrap();
        assert_eq!(claims["name"], "Alice");
        assert_eq!(claims["video"]["room"], format!("meet-{room_id}"));
        assert_eq!(claims["video"]["roomCreate"], false);

        // 3. Invalid inputs & expired room
        let (status, _) = http_request(http_addr, "GET", &format!("/api/rooms/{expired_id}"), None).await;
        assert_eq!(status, 404);
        let (status, _) = http_request(
            http_addr,
            "POST",
            &format!("/api/rooms/{room_id}/token"),
            Some(&format!(r#"{{"name":"{}"}}"#, "a".repeat(MAX_HTTP_BODY_BYTES + 128))),
        )
        .await;
        assert_eq!(status, 413);
        let (status, _) = http_request(http_addr, "GET", &format!("/api/rooms/{room_id}/token"), None).await;
        assert_eq!(status, 405);

        // 4. Close call via control socket -> DeleteRoom + 404
        let closed: CloseCallResponse = control_rpc(
            &ctrl_sock,
            &MeetControlRequest::CloseCall {
                room_id: room_id.clone(),
            },
        )
        .await;
        assert_eq!(
            closed,
            Ok(Some(ClosedCall {
                room_name: "Weekly".to_owned(),
                livekit_deleted: true,
            }))
        );
        let (status, _) = http_request(http_addr, "GET", &format!("/api/rooms/{room_id}"), None).await;
        assert_eq!(status, 404);

        let recorded = lk_requests.lock().await;
        assert_eq!(recorded.len(), 2);
        assert_eq!(recorded[0].0, "/twirp/livekit.RoomService/CreateRoom");
        assert_eq!(recorded[1].0, "/twirp/livekit.RoomService/DeleteRoom");
        drop(recorded);

        shutdown_tx.send(true).unwrap();
        http_task.await.unwrap();
        ctrl_task.await.unwrap();
    }
}
