use std::{
    collections::BTreeMap,
    fs,
    io::Write,
    path::PathBuf,
    sync::{Arc, Mutex, MutexGuard, PoisonError},
    time::Duration,
};

use anyhow::{Context, Result, bail};
use bot_ipc::{
    meet::{ClosedCall, CreatedCall},
    now_secs,
};
use serde::{Deserialize, Serialize};
use tokio::sync::watch;

use crate::{livekit::LiveKitClient, random_url_safe};

pub(crate) const MAX_ROOM_AGE_SECS: u64 = 12 * 60 * 60;
pub(crate) const MAX_ACTIVE_CALLS: usize = 16;
const RECONCILE_INTERVAL: Duration = Duration::from_secs(60);
const ROOM_ID_BYTES: usize = 16;

#[derive(Clone)]
pub(crate) struct CallService {
    livekit: LiveKitClient,
    calls: Arc<CallStore>,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
struct ManagedCall {
    name: String,
    created_at: u64,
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

    fn lock(&self) -> MutexGuard<'_, ManagedCalls> {
        self.calls.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn snapshot(&self) -> ManagedCalls {
        self.lock().clone()
    }

    fn get_active(&self, room_id: &str, now: u64) -> Option<ManagedCall> {
        self.lock()
            .get(room_id)
            .filter(|call| !call.is_expired(now))
            .cloned()
    }

    fn active_count(&self, now: u64) -> usize {
        self.lock()
            .values()
            .filter(|call| !call.is_expired(now))
            .count()
    }

    fn insert(&self, room_id: String, call: ManagedCall) -> Result<()> {
        let mut calls = self.lock();
        calls.insert(room_id.clone(), call);
        if let Err(error) = self.save(&calls) {
            calls.remove(&room_id);
            return Err(error);
        }
        Ok(())
    }

    fn remove(&self, room_id: &str) -> Result<Option<ManagedCall>> {
        let mut calls = self.lock();
        let Some(removed) = calls.remove(room_id) else {
            return Ok(None);
        };
        if let Err(error) = self.save(&calls) {
            calls.insert(room_id.to_owned(), removed);
            return Err(error);
        }
        Ok(Some(removed))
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

impl CallService {
    pub(crate) fn load(livekit: LiveKitClient, state_path: PathBuf) -> Result<Self> {
        Ok(Self {
            livekit,
            calls: Arc::new(CallStore::load(state_path)?),
        })
    }

    #[cfg(test)]
    pub(crate) fn insert_for_test(&self, room_id: &str, name: &str, created_at: u64) -> Result<()> {
        self.calls.insert(
            room_id.to_owned(),
            ManagedCall {
                name: name.to_owned(),
                created_at,
            },
        )
    }

    pub(crate) fn room_info(&self, room_id: &str) -> Option<String> {
        self.calls
            .get_active(room_id, now_secs())
            .map(|call| call.name)
    }

    pub(crate) fn issue_join_token(
        &self,
        room_id: &str,
        display_name: &str,
    ) -> std::result::Result<IssuedToken, TokenError> {
        let Some(call) = self.calls.get_active(room_id, now_secs()) else {
            return Err(TokenError::NotFound);
        };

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

    pub(crate) async fn create(&self, name: &str) -> Result<CreatedCall> {
        if self.calls.active_count(now_secs()) >= MAX_ACTIVE_CALLS {
            bail!("active call limit ({MAX_ACTIVE_CALLS}) reached");
        }
        let room_id = random_url_safe(ROOM_ID_BYTES)?;

        self.livekit
            .create_room(&room_id)
            .await
            .context("create LiveKit call room")?;

        let created_at = now_secs();
        let call = ManagedCall {
            name: name.to_owned(),
            created_at,
        };
        if let Err(error) = self.calls.insert(room_id.clone(), call) {
            if let Err(cleanup_error) = self.livekit.delete_room(&room_id).await {
                eprintln!(
                    "meetd failed to clean up LiveKit room {room_id} after state save error: {cleanup_error:#}"
                );
            }
            return Err(error);
        }

        Ok(CreatedCall {
            room_id,
            expires_at_secs: created_at.saturating_add(MAX_ROOM_AGE_SECS),
        })
    }

    pub(crate) async fn close(&self, room_id: &str) -> Result<Option<ClosedCall>> {
        let Some(call) = self.calls.remove(room_id)? else {
            return Ok(None);
        };
        let delete_result = self.livekit.delete_room(room_id).await;
        if let Err(error) = &delete_result {
            eprintln!("meetd failed to delete LiveKit room {room_id}: {error:#}");
        }

        Ok(Some(ClosedCall {
            room_name: call.name,
            livekit_deleted: delete_result.is_ok(),
        }))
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
        let now = now_secs();
        let expired: Vec<String> = self
            .calls
            .snapshot()
            .into_iter()
            .filter(|(_, call)| call.is_expired(now))
            .map(|(room_id, _)| room_id)
            .collect();

        for room_id in expired {
            if let Err(error) = self.close(&room_id).await {
                eprintln!("meetd failed to expire call {room_id}: {error:#}");
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use bot_ipc::test_support::TestDir;

    use super::*;

    #[tokio::test]
    async fn create_enforces_active_call_limit_excluding_expired_rooms() {
        let dir = TestDir::new("meetd-call-limit");
        let livekit = LiveKitClient::new(
            "127.0.0.1:9".parse().unwrap(),
            "wss://rtc.matrix.odarah.org".to_owned(),
            "tuwunel".to_owned(),
            "secret".to_owned(),
        );
        let service = CallService::load(livekit, dir.path().join("calls.json")).unwrap();
        let now = now_secs();

        // Expired entries must not count toward MAX_ACTIVE_CALLS.
        service
            .insert_for_test(
                "ExpiredRoomId000001",
                "Expired",
                now.saturating_sub(MAX_ROOM_AGE_SECS + 10),
            )
            .unwrap();
        for i in 0..MAX_ACTIVE_CALLS {
            service
                .insert_for_test(&format!("ActiveRoomId0000{i:02}"), "Active", now)
                .unwrap();
        }

        let err = service
            .create("Overflow")
            .await
            .expect_err("should reject when active calls reach limit");
        assert!(err.to_string().contains("active call limit"));
    }
}
