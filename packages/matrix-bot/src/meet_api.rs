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
    mut shutdown: watch::Receiver<bool>,
) -> Result<()> {
    let listener = TcpListener::bind(listen_addr)
        .await
        .with_context(|| format!("bind Meet API on {listen_addr}"))?;
    eprintln!("bot event=meet_api_listening addr={listen_addr}");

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
    use super::*;

    #[test]
    fn matches_expected_routes() {
        let valid_id = "AbCdEfGhIjKlMnOpQrStUv";
        assert_eq!(
            match_route(&format!("/api/rooms/{valid_id}")),
            Route::RoomInfo(valid_id)
        );
        assert_eq!(
            match_route(&format!("/api/rooms/{valid_id}/token")),
            Route::IssueToken(valid_id)
        );
        assert_eq!(match_route("/api/rooms/"), Route::NotFound);
        assert_eq!(match_route("/api/rooms/short"), Route::NotFound);
        assert_eq!(match_route("/api/rooms/short/token"), Route::NotFound);
        assert_eq!(match_route("/api/rooms/a/b/token"), Route::NotFound);
        assert_eq!(
            match_route(&format!("/api/rooms/{valid_id}/other")),
            Route::NotFound
        );
        assert_eq!(match_route("/other"), Route::NotFound);
    }
}
