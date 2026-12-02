use std::{convert::Infallible, net::SocketAddr, time::Duration};

use anyhow::{Context, Result};
use http::{Method, Request, Response, StatusCode, header};
use http_body_util::{BodyExt, Full, Limited};
use hyper::{
    body::{Bytes, Incoming},
    server::conn::http1,
    service::service_fn,
};
use hyper_util::rt::{TokioIo, TokioTimer};
use serde::Deserialize;
use serde_json::json;
use tokio::{net::TcpListener, sync::watch, task::JoinSet};

use crate::call::{CallService, TokenError, is_valid_room_id, validate_participant_name};

const MAX_BODY_BYTES: usize = 4096;
const HEADER_READ_TIMEOUT: Duration = Duration::from_secs(10);
const SHUTDOWN_DRAIN_TIMEOUT: Duration = Duration::from_secs(5);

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

pub(crate) async fn serve(
    listen_addr: SocketAddr,
    calls: CallService,
    shutdown: watch::Receiver<bool>,
) -> Result<()> {
    let listener = TcpListener::bind(listen_addr)
        .await
        .with_context(|| format!("bind Meet API on {listen_addr}"))?;
    eprintln!("bot event=meet_api_listening addr={listen_addr}");
    serve_listener(listener, calls, shutdown).await
}

async fn serve_listener(
    listener: TcpListener,
    calls: CallService,
    mut shutdown: watch::Receiver<bool>,
) -> Result<()> {
    let mut connections = JoinSet::new();

    loop {
        tokio::select! {
            accept = listener.accept() => {
                let (stream, _peer) = match accept {
                    Ok(conn) => conn,
                    Err(error) => {
                        eprintln!("meet API accept failed: {error}");
                        continue;
                    }
                };
                let calls = calls.clone();
                connections.spawn(async move {
                    let io = TokioIo::new(stream);
                    let service = service_fn(move |req| {
                        let calls = calls.clone();
                        async move { Ok::<_, Infallible>(handle_request(req, calls).await) }
                    });
                    if let Err(error) = http1::Builder::new()
                        .timer(TokioTimer::new())
                        .header_read_timeout(HEADER_READ_TIMEOUT)
                        .serve_connection(io, service)
                        .await
                    {
                        eprintln!("meet API connection error: {error}");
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
    Ok(())
}

async fn handle_request(req: Request<Incoming>, calls: CallService) -> Response<Full<Bytes>> {
    let path = req.uri().path().to_owned();
    let method = req.method().clone();

    match (&method, match_route(&path)) {
        (&Method::GET, Route::RoomInfo(room_id)) => handle_room_info(room_id, calls).await,
        (&Method::POST, Route::IssueToken(room_id)) => {
            handle_issue_token(req, room_id, calls).await
        }
        (_, Route::RoomInfo(_) | Route::IssueToken(_)) => {
            error_response(StatusCode::METHOD_NOT_ALLOWED, "Method not allowed")
        }
        (_, Route::NotFound) => error_response(StatusCode::NOT_FOUND, "Not found"),
    }
}

async fn handle_room_info(room_id: &str, calls: CallService) -> Response<Full<Bytes>> {
    match calls.room_info(room_id).await {
        Some(name) => json_response(StatusCode::OK, &json!({ "name": name })),
        None => error_response(StatusCode::NOT_FOUND, "Room not found or closed"),
    }
}

async fn handle_issue_token(
    req: Request<Incoming>,
    room_id: &str,
    calls: CallService,
) -> Response<Full<Bytes>> {
    let collected = match Limited::new(req.into_body(), MAX_BODY_BYTES).collect().await {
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
        Err(message) => return error_response(StatusCode::BAD_REQUEST, message),
    };

    match calls.issue_join_token(room_id, display_name).await {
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
            eprintln!("failed to issue LiveKit join token: {error:#}");
            error_response(StatusCode::BAD_GATEWAY, "Failed to prepare call room")
        }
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

#[cfg(test)]
mod tests {
    use std::sync::Arc;

    use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
    use tokio::sync::Mutex;

    use super::*;
    use crate::{livekit::LiveKitClient, now_secs, random_url_safe};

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

    #[tokio::test]
    async fn meet_api_http_lifecycle_and_validation() {
        let (lk_addr, lk_requests) = start_mock_livekit().await;
        let state_dir = std::env::temp_dir().join(format!(
            "matrix-bot-meet-api-test-{}",
            random_url_safe(8).unwrap()
        ));
        std::fs::create_dir_all(&state_dir).unwrap();

        let http = reqwest::Client::new();
        let matrix = matrix_sdk::Client::builder()
            .homeserver_url("http://127.0.0.1:1")
            .build()
            .await
            .unwrap();
        let livekit = LiveKitClient::new(
            http.clone(),
            format!("http://{lk_addr}"),
            "wss://rtc.matrix.odarah.org".to_owned(),
            "tuwunel".to_owned(),
            "integration-test-secret".to_owned(),
        );
        let calls = CallService::load(matrix, livekit, state_dir.join("calls.json")).unwrap();

        let active_id = "AbCdEfGhIjKlMnOpQrStUv";
        let expired_id = "ZyXwVuTsRqPoNmLkJiHgFe";
        let now = now_secs().unwrap();
        calls.insert_for_test(active_id, "Weekly", now).await.unwrap();
        calls
            .insert_for_test(expired_id, "Old", now.saturating_sub(13 * 60 * 60))
            .await
            .unwrap();

        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let api_addr = listener.local_addr().unwrap();
        let (shutdown_tx, shutdown_rx) = watch::channel(false);
        let server = tokio::spawn(serve_listener(listener, calls.clone(), shutdown_rx));
        let base = format!("http://{api_addr}");

        // 1. Active room info
        let res = http.get(format!("{base}/api/rooms/{active_id}")).send().await.unwrap();
        assert_eq!(res.status(), StatusCode::OK);
        assert_eq!(res.headers().get(header::CACHE_CONTROL).unwrap(), "no-store");
        let body: serde_json::Value = res.json().await.unwrap();
        assert_eq!(body["name"], "Weekly");

        // 2. Issue join token
        let res = http
            .post(format!("{base}/api/rooms/{active_id}/token"))
            .json(&json!({ "name": "  Alice  " }))
            .send()
            .await
            .unwrap();
        assert_eq!(res.status(), StatusCode::OK);
        assert_eq!(res.headers().get(header::CACHE_CONTROL).unwrap(), "no-store");
        let body: serde_json::Value = res.json().await.unwrap();
        assert_eq!(body["serverUrl"], "wss://rtc.matrix.odarah.org");
        assert_eq!(body["roomName"], "Weekly");
        let jwt_parts: Vec<&str> = body["token"].as_str().unwrap().split('.').collect();
        assert_eq!(jwt_parts.len(), 3);
        let claims: serde_json::Value =
            serde_json::from_slice(&URL_SAFE_NO_PAD.decode(jwt_parts[1]).unwrap()).unwrap();
        assert_eq!(claims["name"], "Alice");
        assert_eq!(claims["video"]["room"], format!("meet-{active_id}"));
        assert_eq!(claims["video"]["roomCreate"], false);

        // 3. Invalid inputs (400 / 413 / 405 / 404)
        let res = http
            .post(format!("{base}/api/rooms/{active_id}/token"))
            .body("{invalid")
            .send()
            .await
            .unwrap();
        assert_eq!(res.status(), StatusCode::BAD_REQUEST);

        let res = http
            .post(format!("{base}/api/rooms/{active_id}/token"))
            .json(&json!({ "name": "bad\nname" }))
            .send()
            .await
            .unwrap();
        assert_eq!(res.status(), StatusCode::BAD_REQUEST);

        let oversized = "a".repeat(MAX_BODY_BYTES + 128);
        let res = http
            .post(format!("{base}/api/rooms/{active_id}/token"))
            .json(&json!({ "name": oversized }))
            .send()
            .await
            .unwrap();
        assert_eq!(res.status(), StatusCode::PAYLOAD_TOO_LARGE);

        let res = http
            .get(format!("{base}/api/rooms/{active_id}/token"))
            .send()
            .await
            .unwrap();
        assert_eq!(res.status(), StatusCode::METHOD_NOT_ALLOWED);

        let res = http
            .post(format!("{base}/api/rooms/{active_id}"))
            .send()
            .await
            .unwrap();
        assert_eq!(res.status(), StatusCode::METHOD_NOT_ALLOWED);

        for missing in [
            "/api/rooms/",
            "/api/rooms/short",
            "/api/rooms/short/token",
            "/api/rooms/a/b/token",
            "/other",
        ] {
            let res = http.get(format!("{base}{missing}")).send().await.unwrap();
            assert_eq!(res.status(), StatusCode::NOT_FOUND, "path {missing}");
        }

        // 4. Expired room returns 404 on both GET and POST /token
        let res = http.get(format!("{base}/api/rooms/{expired_id}")).send().await.unwrap();
        assert_eq!(res.status(), StatusCode::NOT_FOUND);
        let res = http
            .post(format!("{base}/api/rooms/{expired_id}/token"))
            .json(&json!({ "name": "Bob" }))
            .send()
            .await
            .unwrap();
        assert_eq!(res.status(), StatusCode::NOT_FOUND);

        // 5. Closing active room calls LiveKit DeleteRoom and immediately yields 404
        calls.close(active_id).await.unwrap();
        let recorded = lk_requests.lock().await;
        assert_eq!(recorded.len(), 1);
        assert_eq!(recorded[0].0, "/twirp/livekit.RoomService/DeleteRoom");
        assert_eq!(recorded[0].1["room"], format!("meet-{active_id}"));
        drop(recorded);

        let res = http.get(format!("{base}/api/rooms/{active_id}")).send().await.unwrap();
        assert_eq!(res.status(), StatusCode::NOT_FOUND);
        let res = http
            .post(format!("{base}/api/rooms/{active_id}/token"))
            .json(&json!({ "name": "Alice" }))
            .send()
            .await
            .unwrap();
        assert_eq!(res.status(), StatusCode::NOT_FOUND);

        // 6. Graceful shutdown
        drop(http);
        shutdown_tx.send(true).unwrap();
        server.await.unwrap().unwrap();
        let _ = std::fs::remove_dir_all(&state_dir);
    }
}
