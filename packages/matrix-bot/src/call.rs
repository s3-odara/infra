use std::{collections::BTreeMap, fs, io::Write, path::PathBuf, sync::Arc, time::Duration};

use anyhow::{Context, Result, bail};
use matrix_sdk::{
    Client, Room,
    ruma::{OwnedRoomId, OwnedTransactionId, events::room::message::RoomMessageEventContent},
};
use serde::{Deserialize, Serialize};
use tokio::sync::{Mutex, watch};

use crate::{livekit::LiveKitClient, now_secs, random_url_safe};

const MEET_BASE: &str = "https://meet.odarah.org/r/";
const MAX_ROOM_AGE_SECS: u64 = 12 * 60 * 60;
const RECONCILE_INTERVAL: Duration = Duration::from_secs(60);
const ROOM_ID_BYTES: usize = 16;
const E2EE_KEY_BYTES: usize = 16;

#[derive(Clone)]
pub(crate) struct CallService {
    matrix: Client,
    livekit: LiveKitClient,
    calls: Arc<CallStore>,
    close_lock: Arc<Mutex<()>>,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
struct ManagedCall {
    name: String,
    created_at: u64,
    control_room_id: String,
}

impl ManagedCall {
    fn is_expired(&self, now: u64) -> bool {
        now.saturating_sub(self.created_at) >= MAX_ROOM_AGE_SECS
    }
}

type ManagedCalls = BTreeMap<String, ManagedCall>;

struct CallStore {
    path: PathBuf,
    calls: Mutex<ManagedCalls>,
}

impl CallStore {
    fn load(path: PathBuf) -> Result<Self> {
        let calls = match fs::read(&path) {
            Ok(bytes) => serde_json::from_slice(&bytes)
                .with_context(|| format!("decode {}", path.display()))?,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => BTreeMap::new(),
            Err(error) => return Err(error).with_context(|| format!("read {}", path.display())),
        };
        Ok(Self {
            path,
            calls: Mutex::new(calls),
        })
    }

    async fn snapshot(&self) -> ManagedCalls {
        self.calls.lock().await.clone()
    }

    async fn get(&self, room_id: &str) -> Option<ManagedCall> {
        self.calls.lock().await.get(room_id).cloned()
    }

    async fn insert(&self, room_id: String, call: ManagedCall) -> Result<()> {
        let mut calls = self.calls.lock().await;
        calls.insert(room_id, call);
        self.save(&calls)
    }

    async fn remove(&self, room_id: &str) -> Result<Option<ManagedCall>> {
        let mut calls = self.calls.lock().await;
        let removed = calls.remove(room_id);
        self.save(&calls)?;
        Ok(removed)
    }

    fn save(&self, calls: &ManagedCalls) -> Result<()> {
        let parent = self
            .path
            .parent()
            .context("managed call state has no parent")?;
        fs::create_dir_all(parent)?;
        let temporary = self.path.with_extension("json.tmp");
        let mut file = fs::File::create(&temporary)?;
        file.write_all(&serde_json::to_vec_pretty(calls)?)?;
        file.sync_all()?;
        fs::rename(&temporary, &self.path)?;
        Ok(())
    }
}

pub(crate) struct IssuedToken {
    pub(crate) server_url: String,
    pub(crate) token: String,
    pub(crate) room_name: String,
}

pub(crate) enum TokenError {
    NotFound,
    Backend(anyhow::Error),
}

#[derive(Clone, Copy)]
enum CloseReason {
    Manual,
    MaxAge,
}

impl CloseReason {
    fn description(self) -> &'static str {
        match self {
            Self::Manual => "管理者のcloseコマンド",
            Self::MaxAge => "作成から12時間経過",
        }
    }
}

impl CallService {
    pub(crate) fn load(
        matrix: Client,
        livekit: LiveKitClient,
        state_path: PathBuf,
    ) -> Result<Self> {
        Ok(Self {
            matrix,
            livekit,
            calls: Arc::new(CallStore::load(state_path)?),
            close_lock: Arc::new(Mutex::new(())),
        })
    }

    pub(crate) async fn is_managed(&self, room_id: &str) -> bool {
        self.calls.get(room_id).await.is_some()
    }

    #[cfg(test)]
    pub(crate) async fn insert_for_test(
        &self,
        room_id: &str,
        name: &str,
        created_at: u64,
    ) -> Result<()> {
        self.calls
            .insert(
                room_id.to_owned(),
                ManagedCall {
                    name: name.to_owned(),
                    created_at,
                    control_room_id: "!dm:matrix.odarah.org".to_owned(),
                },
            )
            .await
    }

    pub(crate) async fn room_info(&self, room_id: &str) -> Option<String> {
        let call = self.calls.get(room_id).await?;
        let now = now_secs().ok()?;
        if call.is_expired(now) {
            return None;
        }
        Some(call.name)
    }

    pub(crate) async fn issue_join_token(
        &self,
        room_id: &str,
        display_name: &str,
    ) -> std::result::Result<IssuedToken, TokenError> {
        let _guard = self.close_lock.lock().await;
        let Some(call) = self.calls.get(room_id).await else {
            return Err(TokenError::NotFound);
        };
        let now = now_secs().map_err(TokenError::Backend)?;
        if call.is_expired(now) {
            return Err(TokenError::NotFound);
        }

        let token = self
            .livekit
            .issue_join_token(room_id, display_name)
            .map_err(TokenError::Backend)?;

        Ok(IssuedToken {
            server_url: self.livekit.ws_url().to_owned(),
            token,
            room_name: call.name,
        })
    }

    pub(crate) async fn create(&self, control_room: &Room, name: &str) -> Result<()> {
        let room_id = random_url_safe(ROOM_ID_BYTES)?;
        let e2ee_key = random_url_safe(E2EE_KEY_BYTES)?;

        self.livekit
            .create_room(&room_id)
            .await
            .context("create LiveKit call room")?;

        let call = ManagedCall {
            name: name.to_owned(),
            created_at: now_secs()?,
            control_room_id: control_room.room_id().to_string(),
        };
        {
            let _guard = self.close_lock.lock().await;
            self.calls.insert(room_id.clone(), call).await?;
        }

        let link = call_url(&room_id, &e2ee_key);
        control_room
            .send(RoomMessageEventContent::text_plain(format!(
                "通話を作成しました（{name}）。\n{link}\n\n閉じる: call close {room_id}"
            )))
            .await?;
        Ok(())
    }

    pub(crate) async fn close(&self, room_id: &str) -> Result<()> {
        self.close_with_reason(room_id, CloseReason::Manual).await
    }

    async fn close_with_reason(&self, room_id: &str, reason: CloseReason) -> Result<()> {
        let (call, delete_result) = {
            let _guard = self.close_lock.lock().await;
            let Some(call) = self.calls.remove(room_id).await? else {
                return Ok(());
            };
            let delete_result = self.livekit.delete_room(room_id).await;
            (call, delete_result)
        };

        if let Err(error) = &delete_result {
            eprintln!("failed to delete LiveKit room {room_id}: {error:#}");
        }

        if let Ok(control_room_id) = call.control_room_id.parse::<OwnedRoomId>()
            && let Some(dm) = self.matrix.get_room(&control_room_id)
        {
            if delete_result.is_err() {
                let _ = dm
                    .send(RoomMessageEventContent::text_plain(
                        "注意: LiveKit上の通話切断に失敗しました（新規参加は停止済み）。",
                    ))
                    .await;
            }
            let txn_id: OwnedTransactionId =
                format!("call-close-{room_id}-{}", call.created_at).into();
            let _ = dm
                .send(RoomMessageEventContent::text_plain(format!(
                    "通話「{}」({room_id}) を閉鎖しました（{}）。",
                    call.name,
                    reason.description()
                )))
                .with_transaction_id(txn_id)
                .await;
        }
        Ok(())
    }

    pub(crate) async fn wait_for_idle(&self) {
        let _guard = self.close_lock.lock().await;
    }

    pub(crate) async fn reconcile_loop(self, mut shutdown: watch::Receiver<bool>) {
        let mut interval = tokio::time::interval(RECONCILE_INTERVAL);
        interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        loop {
            tokio::select! {
                _ = interval.tick() => self.reconcile_expired().await,
                _ = shutdown.changed() => {
                    if *shutdown.borrow() {
                        break;
                    }
                }
            }
        }
    }

    async fn reconcile_expired(&self) {
        let now = match now_secs() {
            Ok(now) => now,
            Err(error) => {
                eprintln!("failed to read clock while reconciling calls: {error:#}");
                return;
            }
        };
        for (room_id, call) in self.calls.snapshot().await {
            if !call.is_expired(now) {
                continue;
            }
            if let Err(error) = self.close_with_reason(&room_id, CloseReason::MaxAge).await {
                eprintln!("failed to close expired call {room_id}: {error:#}");
            }
        }
    }
}

pub(crate) fn is_valid_room_id(room_id: &str) -> bool {
    (16..=64).contains(&room_id.len())
        && room_id
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || byte == b'-' || byte == b'_')
}

pub(crate) fn validate_participant_name(raw: &str) -> std::result::Result<&str, &'static str> {
    let name = raw.trim();
    if name.is_empty() {
        return Err("Display name is required");
    }
    if name.chars().count() > 64 || name.chars().any(char::is_control) {
        return Err("Display name must be 64 characters or fewer without control characters");
    }
    Ok(name)
}

pub(crate) fn parse_call_name(body: &str) -> Result<Option<&str>> {
    let Some(name) = body.strip_prefix("call create ") else {
        return Ok(None);
    };
    let name = name.trim();
    if name.is_empty() {
        bail!("通話名を指定してください: call create <通話名>");
    }
    if name.chars().count() > 100 || name.chars().any(char::is_control) {
        bail!("通話名は制御文字を含まない100文字以内にしてください");
    }
    Ok(Some(name))
}

pub(crate) fn parse_close_room(body: &str) -> Result<Option<&str>> {
    let Some(room_id) = body.strip_prefix("call close ") else {
        return Ok(None);
    };
    let room_id = room_id.trim();
    if !is_valid_room_id(room_id) {
        bail!("call closeには有効な通話IDを指定してください");
    }
    Ok(Some(room_id))
}

fn call_url(room_id: &str, e2ee_key: &str) -> String {
    format!("{MEET_BASE}{room_id}#{e2ee_key}")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_call_commands() {
        assert_eq!(
            parse_call_name("call create Weekly call").unwrap(),
            Some("Weekly call")
        );
        assert_eq!(
            parse_close_room("call close AbCdEfGhIjKlMnOpQrStUv").unwrap(),
            Some("AbCdEfGhIjKlMnOpQrStUv")
        );
        assert!(parse_call_name("call create   ").is_err());
        assert!(parse_close_room("call close nope").is_err());
        assert!(parse_close_room("call close ../etc/passwd").is_err());
    }

    #[test]
    fn validates_participant_names() {
        assert_eq!(validate_participant_name("  Alice  ").unwrap(), "Alice");
        assert!(validate_participant_name("   ").is_err());
        assert!(validate_participant_name("bad\nname").is_err());
    }
}
