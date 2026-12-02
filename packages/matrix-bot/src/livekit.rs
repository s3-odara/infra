use std::sync::Arc;

use anyhow::{Context, Result, bail};
use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use hmac::{Hmac, KeyInit, Mac};
use serde_json::json;
use sha2::Sha256;

use crate::{now_secs, random_url_safe};

type HmacSha256 = Hmac<Sha256>;

const LIVEKIT_ROOM_PREFIX: &str = "meet-";
const PARTICIPANT_IDENTITY_PREFIX: &str = "meet:";
const ROOM_EMPTY_TIMEOUT_SECS: u32 = 12 * 60 * 60;
const ROOM_DEPARTURE_TIMEOUT_SECS: u32 = 12 * 60 * 60;
const ROOM_MAX_PARTICIPANTS: u32 = 20;
const ADMIN_TOKEN_TTL_SECS: u64 = 60;
const JOIN_TOKEN_TTL_SECS: u64 = 15 * 60;

#[derive(Clone)]
pub(crate) struct LiveKitClient {
    http: reqwest::Client,
    api_base: Arc<str>,
    ws_url: Arc<str>,
    api_key: Arc<str>,
    api_secret: Arc<str>,
}

impl LiveKitClient {
    pub(crate) fn new(
        http: reqwest::Client,
        api_base: String,
        ws_url: String,
        api_key: String,
        api_secret: String,
    ) -> Self {
        Self {
            http,
            api_base: api_base.trim_end_matches('/').to_owned().into(),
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
        let url = format!("{}/twirp/livekit.RoomService/{method}", self.api_base);
        let response = self
            .http
            .post(url)
            .bearer_auth(token)
            .json(body)
            .send()
            .await
            .with_context(|| format!("LiveKit {method} request"))?;
        let status = response.status();
        if allow_not_found && status == reqwest::StatusCode::NOT_FOUND {
            return Ok(());
        }
        if !status.is_success() {
            let text = response.text().await.unwrap_or_default();
            bail!("LiveKit {method} failed: HTTP {status}: {text}");
        }
        Ok(())
    }

    pub(crate) fn issue_join_token(&self, room_id: &str, display_name: &str) -> Result<String> {
        let now = now_secs()?;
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
        let now = now_secs()?;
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
            reqwest::Client::new(),
            "http://10.77.3.15:7880".to_owned(),
            "wss://rtc.matrix.odarah.org".to_owned(),
            "tuwunel".to_owned(),
            secret.to_owned(),
        );
        let token = client.issue_join_token("abc123", "Alice").unwrap();
        let parts: Vec<&str> = token.split('.').collect();
        assert_eq!(parts.len(), 3);

        // Verify HMAC-SHA256 signature.
        let mut mac = HmacSha256::new_from_slice(secret.as_bytes()).unwrap();
        mac.update(format!("{}.{}", parts[0], parts[1]).as_bytes());
        let expected_sig = URL_SAFE_NO_PAD.encode(mac.finalize().into_bytes());
        assert_eq!(parts[2], expected_sig);

        let header: serde_json::Value =
            serde_json::from_slice(&URL_SAFE_NO_PAD.decode(parts[0]).unwrap()).unwrap();
        assert_eq!(header["alg"], "HS256");
        assert_eq!(header["typ"], "JWT");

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
