use std::{net::SocketAddr, sync::Arc, time::Duration};

use anyhow::{Context, Result, bail};
use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use bot_ipc::now_secs;
use hmac::{Hmac, KeyInit, Mac};
use http::{Method, Request, header};
use http_body_util::{BodyExt, Full, Limited};
use hyper::{body::Bytes, client::conn::http1};
use hyper_util::rt::TokioIo;
use serde_json::json;
use sha2::Sha256;
use tokio::net::TcpStream;

use crate::random_url_safe;

type HmacSha256 = Hmac<Sha256>;

const LIVEKIT_ROOM_PREFIX: &str = "meet-";
const PARTICIPANT_IDENTITY_PREFIX: &str = "meet:";
const ROOM_EMPTY_TIMEOUT_SECS: u32 = 12 * 60 * 60;
const ROOM_DEPARTURE_TIMEOUT_SECS: u32 = 12 * 60 * 60;
const ROOM_MAX_PARTICIPANTS: u32 = 20;
const ADMIN_TOKEN_TTL_SECS: u64 = 60;
const JOIN_TOKEN_TTL_SECS: u64 = 15 * 60;
const LIVEKIT_HTTP_TIMEOUT: Duration = Duration::from_secs(10);
const MAX_LIVEKIT_RESPONSE_BYTES: usize = 64 * 1024;

#[derive(Clone)]
pub(crate) struct LiveKitClient {
    api_addr: SocketAddr,
    ws_url: Arc<str>,
    api_key: Arc<str>,
    api_secret: Arc<str>,
}

impl LiveKitClient {
    pub(crate) fn new(
        api_addr: SocketAddr,
        ws_url: String,
        api_key: String,
        api_secret: String,
    ) -> Self {
        Self {
            api_addr,
            ws_url: ws_url.into(),
            api_key: api_key.into(),
            api_secret: api_secret.into(),
        }
    }

    pub(crate) fn ws_url(&self) -> &str {
        &self.ws_url
    }

    pub(crate) async fn create_room(&self, room_id: &str) -> Result<()> {
        self.twirp_post(
            "CreateRoom",
            &json!({
                "name": livekit_room_name(room_id),
                "empty_timeout": ROOM_EMPTY_TIMEOUT_SECS,
                "departure_timeout": ROOM_DEPARTURE_TIMEOUT_SECS,
                "max_participants": ROOM_MAX_PARTICIPANTS,
            }),
            false,
        )
        .await
    }

    pub(crate) async fn delete_room(&self, room_id: &str) -> Result<()> {
        self.twirp_post(
            "DeleteRoom",
            &json!({
                "room": livekit_room_name(room_id),
            }),
            true,
        )
        .await
    }

    async fn twirp_post(
        &self,
        method: &str,
        body: &serde_json::Value,
        allow_not_found: bool,
    ) -> Result<()> {
        let token = self.sign_admin_token()?;
        let body_bytes = serde_json::to_vec(body).context("encode LiveKit Twirp request")?;
        let api_addr = self.api_addr;
        let path = format!("/twirp/livekit.RoomService/{method}");

        let (status, body) = tokio::time::timeout(LIVEKIT_HTTP_TIMEOUT, async {
            let stream = TcpStream::connect(api_addr)
                .await
                .with_context(|| format!("connect to LiveKit API on {api_addr}"))?;
            let (mut sender, conn) = http1::handshake(TokioIo::new(stream))
                .await
                .with_context(|| format!("HTTP/1.1 handshake with LiveKit API on {api_addr}"))?;
            tokio::spawn(async move {
                let _ = conn.await;
            });

            let request = Request::builder()
                .method(Method::POST)
                .uri(&path)
                .header(header::HOST, api_addr.to_string())
                .header(header::AUTHORIZATION, format!("Bearer {token}"))
                .header(header::CONTENT_TYPE, "application/json")
                .header(header::CONNECTION, "close")
                .body(Full::new(Bytes::from(body_bytes)))
                .context("build LiveKit Twirp request")?;

            let response = sender
                .send_request(request)
                .await
                .with_context(|| format!("send LiveKit {method} request"))?;
            let status = response.status();
            let collected = Limited::new(response.into_body(), MAX_LIVEKIT_RESPONSE_BYTES)
                .collect()
                .await
                .map_err(|e| anyhow::anyhow!("read LiveKit {method} response: {e}"))?;
            Ok::<_, anyhow::Error>((status, collected.to_bytes()))
        })
        .await
        .with_context(|| format!("LiveKit {method} request timed out"))??;

        if allow_not_found && status.as_u16() == 404 {
            return Ok(());
        }
        if !status.is_success() {
            let text = String::from_utf8_lossy(&body);
            bail!("LiveKit {method} failed: HTTP {}: {text}", status.as_u16());
        }
        Ok(())
    }

    pub(crate) fn issue_join_token(&self, room_id: &str, display_name: &str) -> Result<String> {
        let now = now_secs();
        let identity = format!("{PARTICIPANT_IDENTITY_PREFIX}{}", random_url_safe(12)?);
        let payload = json!({
            "iss": self.api_key.as_ref(),
            "sub": identity,
            "name": display_name,
            "nbf": now.saturating_sub(10),
            "exp": now + JOIN_TOKEN_TTL_SECS,
            "video": {
                "roomJoin": true,
                "room": livekit_room_name(room_id),
                "roomCreate": false,
                "canPublish": true,
                "canSubscribe": true,
                "canPublishData": true,
            }
        });
        sign_hs256_jwt(&payload, self.api_secret.as_bytes())
    }

    fn sign_admin_token(&self) -> Result<String> {
        let now = now_secs();
        let payload = json!({
            "iss": self.api_key.as_ref(),
            "nbf": now.saturating_sub(10),
            "exp": now + ADMIN_TOKEN_TTL_SECS,
            "video": {
                "roomCreate": true,
            }
        });
        sign_hs256_jwt(&payload, self.api_secret.as_bytes())
    }
}

pub(crate) fn livekit_room_name(room_id: &str) -> String {
    format!("{LIVEKIT_ROOM_PREFIX}{room_id}")
}

fn sign_hs256_jwt(payload: &serde_json::Value, secret: &[u8]) -> Result<String> {
    let header_b64 = URL_SAFE_NO_PAD.encode(br#"{"alg":"HS256","typ":"JWT"}"#);
    let payload_bytes = serde_json::to_vec(payload).context("encode JWT payload")?;
    let payload_b64 = URL_SAFE_NO_PAD.encode(payload_bytes);
    let signing_input = format!("{header_b64}.{payload_b64}");

    let mut mac = HmacSha256::new_from_slice(secret).context("initialize HMAC-SHA256")?;
    mac.update(signing_input.as_bytes());
    let signature_b64 = URL_SAFE_NO_PAD.encode(mac.finalize().into_bytes());
    Ok(format!("{signing_input}.{signature_b64}"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn signs_valid_livekit_join_jwt() {
        let secret = "test-secret-key-for-unit-test";
        let client = LiveKitClient::new(
            "10.77.3.15:7880".parse().unwrap(),
            "wss://rtc.matrix.odarah.org".to_owned(),
            "tuwunel".to_owned(),
            secret.to_owned(),
        );
        let token = client.issue_join_token("abc123", "Alice").unwrap();
        let parts: Vec<&str> = token.split('.').collect();
        assert_eq!(parts.len(), 3);

        let mut mac = HmacSha256::new_from_slice(secret.as_bytes()).unwrap();
        mac.update(format!("{}.{}", parts[0], parts[1]).as_bytes());
        let expected_sig = URL_SAFE_NO_PAD.encode(mac.finalize().into_bytes());
        assert_eq!(parts[2], expected_sig);

        let payload: serde_json::Value =
            serde_json::from_slice(&URL_SAFE_NO_PAD.decode(parts[1]).unwrap()).unwrap();
        assert_eq!(payload["iss"], "tuwunel");
        assert_eq!(payload["name"], "Alice");
        assert!(payload["sub"].as_str().unwrap().starts_with("meet:"));
        assert_eq!(payload["video"]["room"], "meet-abc123");
        assert_eq!(payload["video"]["roomJoin"], true);
        assert_eq!(payload["video"]["roomCreate"], false);
        assert_eq!(payload["video"]["canPublishData"], true);
    }
}
