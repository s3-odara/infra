mod call;
mod invite;
mod livekit;
mod meet_api;
mod session;

use std::{
    env,
    io::{self, IsTerminal},
    net::SocketAddr,
    path::PathBuf,
    sync::Arc,
    time::{Duration, SystemTime, UNIX_EPOCH},
};

use anyhow::{Context, Result, bail, ensure};
use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use call::CallService;
use livekit::LiveKitClient;
use matrix_sdk::{
    Room, RoomMemberships, RoomState, SessionMeta,
    authentication::{SessionTokens, matrix::MatrixSession},
    config::SyncSettings,
    deserialized_responses::EncryptionInfo,
    event_handler::Ctx,
    ruma::{
        OwnedDeviceId, OwnedUserId,
        events::room::{
            encrypted::OriginalSyncRoomEncryptedEvent,
            member::{MembershipState, StrippedRoomMemberEvent},
            message::{
                MessageType, OriginalSyncRoomMessageEvent, Relation, RoomMessageEventContent,
            },
        },
    },
    store::StateStoreDataKey,
};
use tokio::sync::watch;

const HOMESERVER: &str = "http://127.0.0.1:8008";
const DEFAULT_LIVEKIT_API_URL: &str = "http://10.77.3.15:7880";
const DEFAULT_LIVEKIT_WS_URL: &str = "wss://rtc.matrix.odarah.org";
const DEFAULT_MEET_LISTEN_ADDR: &str = "10.77.3.14:8081";
pub(crate) const INVITER: &str = "@odara:matrix.odarah.org";
const BOT_USER: &str = "@invite-bot:matrix.odarah.org";

#[derive(Clone)]
struct App {
    http: reqwest::Client,
    access_token: Arc<str>,
    calls: CallService,
}

pub(crate) fn now_secs() -> Result<u64> {
    Ok(SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .context("system clock is before the Unix epoch")?
        .as_secs())
}

pub(crate) fn random_url_safe(num_bytes: usize) -> Result<String> {
    let mut buf = vec![0u8; num_bytes];
    getrandom::fill(&mut buf).context("generate random bytes")?;
    Ok(URL_SAFE_NO_PAD.encode(buf))
}

async fn is_expected_dm(room: &Room) -> Result<bool> {
    let members = room.members(RoomMemberships::ACTIVE).await?;
    Ok(members.len() == 2
        && members
            .iter()
            .any(|member| member.user_id().as_str() == INVITER)
        && members
            .iter()
            .any(|member| member.user_id() == room.own_user_id()))
}

async fn handle_invite(event: StrippedRoomMemberEvent, room: Room) {
    if event.sender.as_str() != INVITER
        || event.state_key != room.own_user_id()
        || event.content.membership != MembershipState::Invite
        || room.state() != RoomState::Invited
    {
        return;
    }
    match is_expected_dm(&room).await {
        Ok(true) => {
            if let Err(error) = room.join().await {
                eprintln!("failed to join authorized DM invitation: {error}");
            }
        }
        Ok(false) => eprintln!("ignored authorized invitation with unexpected active members"),
        Err(error) => eprintln!("failed to validate authorized invitation membership: {error}"),
    }
}

async fn handle_undecryptable(event: OriginalSyncRoomEncryptedEvent, room: Room) {
    if event.sender.as_str() != INVITER {
        return;
    }
    match is_expected_dm(&room).await {
        Ok(true) => {
            eprintln!(
                "could not decrypt message {} in authorized DM (check device verification)",
                event.event_id
            );
        }
        Ok(false) => {}
        Err(error) => {
            eprintln!("failed to validate room for undecryptable event: {error}");
        }
    }
}

async fn handle_message(
    event: OriginalSyncRoomMessageEvent,
    room: Room,
    encryption_info: Option<EncryptionInfo>,
    Ctx(app): Ctx<App>,
) {
    // Request errors can contain tokens or event data; do not dump them.
    if try_handle_message(event, room, encryption_info, app)
        .await
        .is_err()
    {
        eprintln!("message handling failed");
    }
}

async fn try_handle_message(
    event: OriginalSyncRoomMessageEvent,
    room: Room,
    encryption_info: Option<EncryptionInfo>,
    app: App,
) -> Result<()> {
    if event.sender.as_str() != INVITER
        || encryption_info.is_none()
        || matches!(event.content.relates_to, Some(Relation::Replacement(_)))
        || !is_expected_dm(&room).await?
    {
        return Ok(());
    }
    let MessageType::Text(text) = &event.content.msgtype else {
        return Ok(());
    };

    let recognized = text.body == "invite"
        || text.body.starts_with("call create ")
        || text.body.starts_with("call close ");
    if !recognized {
        return Ok(());
    }

    let result: Result<()> = async {
        if text.body == "invite" {
            invite::create_registration_token(&room, &app.http, &app.access_token).await?;
        } else if let Some(name) = call::parse_call_name(&text.body)? {
            app.calls.create(&room, name).await?;
        } else if let Some(room_id) = call::parse_close_room(&text.body)? {
            if !app.calls.is_managed(room_id).await {
                bail!("この通話はbotの管理対象ではありません");
            }
            app.calls.close(room_id).await?;
        }
        Ok(())
    }
    .await;

    if result.is_err() {
        eprintln!("bot request failed");
        room.send(RoomMessageEventContent::text_plain(
            "処理に失敗しました。詳細はbotのjournalを確認してください。",
        ))
        .await
        .context("notify command failure")?;
    }
    Ok(())
}

fn read_password() -> Result<String> {
    let password = match env::var("MATRIX_PASSWORD") {
        Ok(password) if !password.is_empty() => password,
        _ if !io::stdin().is_terminal() => {
            let mut line = String::new();
            io::stdin()
                .read_line(&mut line)
                .context("read password from stdin")?;
            line.trim_end_matches(['\r', '\n']).to_owned()
        }
        _ => String::new(),
    };
    ensure!(
        !password.is_empty(),
        "bot password is required via MATRIX_PASSWORD or piped stdin"
    );
    Ok(password)
}

#[tokio::main]
async fn main() -> Result<()> {
    let Some(mode) = session::StartupMode::parse(&env::args().skip(1).collect::<Vec<_>>())? else {
        println!(
            "Usage: matrix-bot [--initialize-crypto-store]\n\n\
             --initialize-crypto-store: initialize device keys and cross-signing (reads password from MATRIX_PASSWORD or piped stdin if UIAA is required), then exit."
        );
        return Ok(());
    };
    let access_token: Arc<str> = env::var("MATRIX_ACCESS_TOKEN")
        .context("MATRIX_ACCESS_TOKEN is not set")?
        .into();
    let device_id: OwnedDeviceId = env::var("MATRIX_DEVICE_ID")
        .context("MATRIX_DEVICE_ID is not set")?
        .into();
    let user_id: OwnedUserId = env::var("MATRIX_USER_ID")
        .context("MATRIX_USER_ID is not set")?
        .parse()
        .context("invalid MATRIX_USER_ID")?;
    if user_id.as_str() != BOT_USER {
        bail!("MATRIX_USER_ID must be {BOT_USER}");
    }

    let state_dir = PathBuf::from(
        env::var("STATE_DIRECTORY").unwrap_or_else(|_| "/var/lib/matrix-bot".to_owned()),
    );
    let http = reqwest::Client::builder()
        .timeout(Duration::from_secs(15))
        .build()?;
    let matrix_session = MatrixSession {
        meta: SessionMeta { user_id, device_id },
        tokens: SessionTokens {
            access_token: access_token.to_string(),
            refresh_token: None,
        },
    };
    let store_path = state_dir.join("matrix-sdk");
    let client = match mode {
        session::StartupMode::Initialize => {
            session::initialize(&http, HOMESERVER, &store_path, matrix_session, read_password)
                .await
                .context("Matrix session initialization failed")?;
            eprintln!("bot event=crypto_store_initialized");
            return Ok(());
        }
        session::StartupMode::Restore => {
            session::restore(&http, HOMESERVER, &store_path, matrix_session)
                .await
                .context("Matrix session safety check failed")?
        }
    };
    let livekit_api_key = env::var("LIVEKIT_API_KEY").context("LIVEKIT_API_KEY is not set")?;
    let livekit_api_secret =
        env::var("LIVEKIT_API_SECRET").context("LIVEKIT_API_SECRET is not set")?;
    let livekit_api_url =
        env::var("LIVEKIT_API_URL").unwrap_or_else(|_| DEFAULT_LIVEKIT_API_URL.to_owned());
    let livekit_ws_url =
        env::var("LIVEKIT_WS_URL").unwrap_or_else(|_| DEFAULT_LIVEKIT_WS_URL.to_owned());
    let meet_listen_addr: SocketAddr = env::var("MEET_LISTEN_ADDR")
        .unwrap_or_else(|_| DEFAULT_MEET_LISTEN_ADDR.to_owned())
        .parse()
        .context("invalid MEET_LISTEN_ADDR")?;

    let livekit = LiveKitClient::new(
        http.clone(),
        livekit_api_url,
        livekit_ws_url,
        livekit_api_key,
        livekit_api_secret,
    );
    let calls = CallService::load(
        client.clone(),
        livekit,
        state_dir.join("managed-meet-calls.json"),
    )?;
    let app = App {
        http,
        access_token,
        calls,
    };
    client.add_event_handler(handle_invite);

    let has_sync_token = client
        .state_store()
        .get_kv_data(StateStoreDataKey::SyncToken)
        .await?
        .is_some();
    if !has_sync_token {
        client.sync_once(SyncSettings::default()).await?;
    }
    client.add_event_handler_context(app.clone());
    client.add_event_handler(handle_message);
    client.add_event_handler(handle_undecryptable);

    let (shutdown_tx, shutdown_rx) = watch::channel(false);
    let reconcile = tokio::spawn(app.calls.clone().reconcile_loop(shutdown_rx.clone()));
    let mut meet_api_task = tokio::spawn(meet_api::serve(
        meet_listen_addr,
        app.calls.clone(),
        shutdown_rx,
    ));
    let mut terminate =
        tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())
            .context("install SIGTERM handler")?;

    let sync_result = tokio::select! {
        result = client.sync(SyncSettings::default()) => Some(result),
        result = &mut meet_api_task => {
            let _ = shutdown_tx.send(true);
            let _ = reconcile.await;
            app.calls.wait_for_idle().await;
            result.context("meet API task panicked")??;
            bail!("meet API exited unexpectedly");
        }
        _ = tokio::signal::ctrl_c() => {
            eprintln!("bot event=shutdown signal=SIGINT");
            None
        }
        _ = terminate.recv() => {
            eprintln!("bot event=shutdown signal=SIGTERM");
            None
        }
    };

    let _ = shutdown_tx.send(true);
    let _ = reconcile.await;
    if let Err(error) = meet_api_task.await {
        eprintln!("meet API task join error during shutdown: {error}");
    }
    app.calls.wait_for_idle().await;

    if let Some(result) = sync_result {
        result?;
    }
    Ok(())
}
