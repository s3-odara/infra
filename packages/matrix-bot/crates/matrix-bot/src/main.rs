#![forbid(unsafe_code)]

mod session;

use std::{
    env,
    io::{self, IsTerminal},
    net::SocketAddr,
    path::{Path, PathBuf},
    sync::Arc,
    time::Duration,
};

use anyhow::{Context, Result, bail, ensure};
use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use bot_ipc::{
    async_io::{recv_json_line, send_json_rpc},
    invite::{INVITE_IPC_MAX_RESPONSE_BYTES, InviteResponse},
    landlock::{LandlockPolicy, confine},
    meet::{
        CloseCallResponse, ClosedCall, CreateCallResponse, CreatedCall,
        MEET_CONTROL_MAX_RESPONSE_BYTES, MeetControlRequest, NameError, is_valid_room_id,
        validate_call_name,
    },
    read_credential,
};
use matrix_sdk::{
    Room, RoomMemberships, RoomState, SessionMeta,
    authentication::{SessionTokens, matrix::MatrixSession},
    config::SyncSettings,
    deserialized_responses::EncryptionInfo,
    event_handler::Ctx,
    ruma::{
        OwnedDeviceId, OwnedRoomId, OwnedUserId,
        api::client::{
            filter::{FilterDefinition, RoomEventFilter, RoomFilter},
            sync::sync_events::v3::Filter,
        },
        events::room::{
            encrypted::OriginalSyncRoomEncryptedEvent,
            message::{
                MessageType, OriginalSyncRoomMessageEvent, Relation, RoomMessageEventContent,
            },
        },
    },
    store::StateStoreDataKey,
};
use session::StartupMode;

const INVITE_BASE: &str = "https://cinny.matrix.odarah.org/register/matrix.odarah.org/?token=";
const MEET_BASE: &str = "https://meet.odarah.org/r/";
pub(crate) const INVITER: &str = "@odara:matrix.odarah.org";
const BOT_USER: &str = "@invite-bot:matrix.odarah.org";

const E2EE_KEY_BYTES: usize = 16;
const IPC_TIMEOUT: Duration = Duration::from_secs(20);

#[derive(Clone)]
struct App {
    control_room_id: OwnedRoomId,
    invite_socket: Arc<PathBuf>,
    meetd_socket: Arc<PathBuf>,
}

fn random_e2ee_key() -> Result<String> {
    let mut buf = [0u8; E2EE_KEY_BYTES];
    getrandom::fill(&mut buf).context("generate call E2EE key")?;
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

async fn handle_undecryptable(
    event: OriginalSyncRoomEncryptedEvent,
    room: Room,
    Ctx(app): Ctx<App>,
) {
    if room.room_id() != app.control_room_id || event.sender.as_str() != INVITER {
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
    if let Err(error) = try_handle_message(event, room, encryption_info, app).await {
        eprintln!("message handling failed: {error:#}");
    }
}

#[derive(Debug, PartialEq, Eq)]
enum Command<'a> {
    Invite,
    CallCreate(&'a str),
    CallClose(&'a str),
}

impl Command<'_> {
    fn label(&self) -> &'static str {
        match self {
            Command::Invite => "invite",
            Command::CallCreate(_) => "call_create",
            Command::CallClose(_) => "call_close",
        }
    }
}

fn parse_command(body: &str) -> Option<std::result::Result<Command<'_>, &'static str>> {
    if body == "invite" {
        return Some(Ok(Command::Invite));
    }
    if body == "call create" {
        return Some(Err("通話名を指定してください: call create <通話名>"));
    }
    if let Some(raw_name) = body.strip_prefix("call create ") {
        return Some(match validate_call_name(raw_name) {
            Ok(name) => Ok(Command::CallCreate(name)),
            Err(NameError::Empty) => Err("通話名を指定してください: call create <通話名>"),
            Err(NameError::Invalid) => Err("通話名は制御文字を含まない100文字以内にしてください"),
        });
    }
    if body == "call close" {
        return Some(Err("call closeには有効な通話IDを指定してください"));
    }
    if let Some(raw_id) = body.strip_prefix("call close ") {
        let room_id = raw_id.trim();
        return Some(if is_valid_room_id(room_id) {
            Ok(Command::CallClose(room_id))
        } else {
            Err("call closeには有効な通話IDを指定してください")
        });
    }
    None
}

async fn try_handle_message(
    event: OriginalSyncRoomMessageEvent,
    room: Room,
    encryption_info: Option<EncryptionInfo>,
    app: App,
) -> Result<()> {
    if room.room_id() != app.control_room_id
        || event.sender.as_str() != INVITER
        || encryption_info.is_none()
        || matches!(event.content.relates_to, Some(Relation::Replacement(_)))
        || !is_expected_dm(&room).await?
    {
        return Ok(());
    }
    let MessageType::Text(text) = &event.content.msgtype else {
        return Ok(());
    };

    let Some(parsed) = parse_command(&text.body) else {
        return Ok(());
    };

    let command = match parsed {
        Ok(command) => command,
        Err(message) => {
            room.send(RoomMessageEventContent::text_plain(message))
                .await
                .context("notify invalid command input")?;
            return Ok(());
        }
    };

    let label = command.label();
    let result = match command {
        Command::Invite => handle_invite_command(&room, &app.invite_socket).await,
        Command::CallCreate(name) => handle_call_create(&room, &app.meetd_socket, name).await,
        Command::CallClose(room_id) => handle_call_close(&room, &app.meetd_socket, room_id).await,
    };

    if let Err(error) = result {
        eprintln!("bot event=command_failed command={label} error={error:#}");
        room.send(RoomMessageEventContent::text_plain(
            "処理に失敗しました。詳細はbotのjournalを確認してください。",
        ))
        .await
        .context("notify command failure")?;
    }
    Ok(())
}

async fn handle_invite_command(room: &Room, invite_socket: &Path) -> Result<()> {
    let response: InviteResponse =
        recv_json_line(invite_socket, INVITE_IPC_MAX_RESPONSE_BYTES, IPC_TIMEOUT).await?;

    let (token, expiry_ms) = match response {
        InviteResponse::Ok { token, expiry_ms } => (token, expiry_ms),
        InviteResponse::Error => bail!("tuwunel-admin failed to create registration token"),
    };
    ensure!(!token.is_empty(), "invite helper response omitted token");

    let encoded: String = url::form_urlencoded::byte_serialize(token.as_bytes()).collect();
    let expiry_ms =
        i64::try_from(expiry_ms).context("registration-token expiry exceeds supported range")?;
    let expiry = chrono::DateTime::from_timestamp_millis(expiry_ms)
        .context("invalid registration-token expiry")?;
    room.send(RoomMessageEventContent::text_plain(format!(
        "{INVITE_BASE}{encoded}\nExpires {}.",
        expiry.to_rfc3339()
    )))
    .await?;
    Ok(())
}

async fn handle_call_create(room: &Room, meetd_socket: &Path, name: &str) -> Result<()> {
    let e2ee_key = random_e2ee_key()?;
    let response: CreateCallResponse = send_json_rpc(
        meetd_socket,
        &MeetControlRequest::CreateCall {
            name: name.to_owned(),
        },
        MEET_CONTROL_MAX_RESPONSE_BYTES,
        IPC_TIMEOUT,
    )
    .await?;

    let Ok(CreatedCall {
        room_id,
        expires_at_secs,
    }) = response
    else {
        bail!("meetd rejected CreateCall request");
    };
    let expiry_secs =
        i64::try_from(expires_at_secs).context("call expiry exceeds supported range")?;
    let expiry = chrono::DateTime::from_timestamp(expiry_secs, 0)
        .context("invalid call expiry timestamp")?;

    room.send(RoomMessageEventContent::text_plain(format!(
        "通話を作成しました（{name}）。\n{MEET_BASE}{room_id}#{e2ee_key}\nExpires {}.\n\n閉じる: call close {room_id}",
        expiry.to_rfc3339()
    )))
    .await?;
    Ok(())
}

async fn handle_call_close(room: &Room, meetd_socket: &Path, room_id: &str) -> Result<()> {
    let response: CloseCallResponse = send_json_rpc(
        meetd_socket,
        &MeetControlRequest::CloseCall {
            room_id: room_id.to_owned(),
        },
        MEET_CONTROL_MAX_RESPONSE_BYTES,
        IPC_TIMEOUT,
    )
    .await?;

    match response {
        Ok(Some(ClosedCall {
            room_name,
            livekit_deleted,
        })) => {
            if !livekit_deleted {
                let _ = room
                    .send(RoomMessageEventContent::text_plain(
                        "注意: LiveKit上の通話切断に失敗しました（新規参加は停止済み）。",
                    ))
                    .await;
            }
            room.send(RoomMessageEventContent::text_plain(format!(
                "通話「{room_name}」({room_id}) を閉鎖しました。"
            )))
            .await?;
            Ok(())
        }
        Ok(None) => {
            room.send(RoomMessageEventContent::text_plain(
                "この通話はbotの管理対象ではありません。",
            ))
            .await?;
            Ok(())
        }
        Err(_) => bail!("meetd failed to close call"),
    }
}

fn build_server_sync_filter(control_room_id: &OwnedRoomId) -> Filter {
    let mut filter = FilterDefinition::empty();
    filter.presence = matrix_sdk::ruma::api::client::filter::Filter::ignore_all();
    filter.account_data = matrix_sdk::ruma::api::client::filter::Filter::ignore_all();
    let mut room = RoomFilter::empty();
    room.rooms = Some(vec![control_room_id.clone()]);
    room.ephemeral = RoomEventFilter::ignore_all();
    room.account_data = RoomEventFilter::ignore_all();
    filter.room = room;
    Filter::FilterDefinition(filter)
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

struct RestoreConfig {
    control_room_id: OwnedRoomId,
    invite_socket: PathBuf,
    meetd_socket: PathBuf,
}

enum RunMode {
    Initialize,
    JoinControlRoom(OwnedRoomId),
    Restore(RestoreConfig),
}

fn main() -> Result<()> {
    let Some(startup_mode) = StartupMode::parse(&env::args().skip(1).collect::<Vec<_>>())? else {
        println!(
            "Usage: matrix-bot [--initialize-crypto-store | --join-control-room <room_id>]\n\n\
             --initialize-crypto-store: initialize device keys and cross-signing, then exit.\n\
             --join-control-room <room_id>: accept an authorized DM invite for <room_id>, then exit."
        );
        return Ok(());
    };

    let access_token = read_credential("matrix-bot-access-token")?;
    let device_id: OwnedDeviceId = read_credential("matrix-bot-device-id")?.into();
    let user_id: OwnedUserId = BOT_USER.parse().expect("static BOT_USER is valid");
    let homeserver_addr: SocketAddr = env::var("MATRIX_HOMESERVER_ADDR")
        .context("MATRIX_HOMESERVER_ADDR is not set")?
        .parse()
        .context("invalid MATRIX_HOMESERVER_ADDR (must be IP:port)")?;
    let homeserver_url = format!("http://{homeserver_addr}");
    let state_dir =
        PathBuf::from(env::var("STATE_DIRECTORY").context("STATE_DIRECTORY is not set")?);

    let prepared =
        session::PreparedSession::prepare(startup_mode.clone(), state_dir.join("matrix-sdk"))?;

    let mode = match startup_mode {
        StartupMode::Initialize => RunMode::Initialize,
        StartupMode::JoinControlRoom(room_id) => RunMode::JoinControlRoom(room_id),
        StartupMode::Restore => RunMode::Restore(RestoreConfig {
            control_room_id: read_credential("matrix-bot-control-room-id")?
                .parse()
                .context("invalid matrix-bot-control-room-id credential")?,
            invite_socket: PathBuf::from(
                env::var("INVITE_HELPER_SOCKET").context("INVITE_HELPER_SOCKET is not set")?,
            ),
            meetd_socket: PathBuf::from(
                env::var("MEETD_CONTROL_SOCKET").context("MEETD_CONTROL_SOCKET is not set")?,
            ),
        }),
    };

    std::fs::create_dir_all(&state_dir)
        .with_context(|| format!("ensure state directory {}", state_dir.display()))?;

    let worker_threads = std::thread::available_parallelism().map_or(1, usize::from);

    let direct_http = reqwest::Client::builder()
        .no_proxy()
        .no_gzip()
        .redirect(reqwest::redirect::Policy::none())
        .timeout(Duration::from_secs(120))
        .build()?;

    let mut unix_connect_dirs = Vec::new();
    if let RunMode::Restore(cfg) = &mode {
        for sock in [&cfg.invite_socket, &cfg.meetd_socket] {
            let parent = sock
                .parent()
                .with_context(|| format!("IPC socket {} has no parent", sock.display()))?
                .to_path_buf();
            if !unix_connect_dirs.contains(&parent) {
                unix_connect_dirs.push(parent);
            }
        }
    }

    // Apply Landlock before starting the multi-threaded Tokio runtime so every
    // worker thread inherits the confinement domain.
    confine(&LandlockPolicy {
        rw_dirs: vec![state_dir, std::env::temp_dir()],
        unix_connect_dirs,
        connect_tcp_ports: vec![homeserver_addr.port()],
        include_runtime_ro: true,
        ..Default::default()
    })?;

    let runtime = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(worker_threads)
        .enable_all()
        .build()
        .context("build Tokio runtime")?;

    let matrix_session = MatrixSession {
        meta: SessionMeta { user_id, device_id },
        tokens: SessionTokens {
            access_token,
            refresh_token: None,
        },
    };

    runtime.block_on(run(
        mode,
        homeserver_url,
        matrix_session,
        direct_http,
        prepared,
    ))
}

async fn run(
    mode: RunMode,
    homeserver: String,
    matrix_session: MatrixSession,
    direct_http: reqwest::Client,
    prepared: session::PreparedSession,
) -> Result<()> {
    match mode {
        RunMode::Initialize => {
            prepared
                .initialize(&direct_http, &homeserver, matrix_session, read_password)
                .await
                .context("Matrix session initialization failed")?;
            eprintln!("bot event=crypto_store_initialized");
            Ok(())
        }
        RunMode::JoinControlRoom(target_room_id) => {
            let client = prepared
                .restore(&direct_http, &homeserver, matrix_session)
                .await
                .context("Matrix session safety check failed")?;
            let filter = build_server_sync_filter(&target_room_id);
            client
                .sync_once(
                    SyncSettings::default()
                        .filter(filter.clone())
                        .timeout(Duration::ZERO),
                )
                .await
                .context("sync before joining control room")?;
            let room = client
                .get_room(&target_room_id)
                .with_context(|| format!("control room {target_room_id} not found in sync"))?;
            match room.state() {
                RoomState::Joined => {
                    ensure!(
                        is_expected_dm(&room).await?,
                        "already joined {target_room_id}, but it is not a 1:1 DM with {INVITER}"
                    );
                    eprintln!("bot event=control_room_already_joined room_id={target_room_id}");
                }
                RoomState::Invited => {
                    room.join().await.context("join invited control room")?;
                    client
                        .sync_once(
                            SyncSettings::default()
                                .filter(filter)
                                .timeout(Duration::ZERO),
                        )
                        .await
                        .context("sync after joining control room")?;
                    if !is_expected_dm(&room).await? {
                        let _ = room.leave().await;
                        bail!(
                            "joined {target_room_id} but active members are not 1:1 DM with {INVITER}; left room"
                        );
                    }
                    eprintln!("bot event=control_room_joined room_id={target_room_id}");
                }
                state => bail!("unexpected state {state:?} for control room {target_room_id}"),
            }
            Ok(())
        }
        RunMode::Restore(cfg) => {
            let client = prepared
                .restore(&direct_http, &homeserver, matrix_session)
                .await
                .context("Matrix session safety check failed")?;
            let server_filter = build_server_sync_filter(&cfg.control_room_id);
            let app = App {
                control_room_id: cfg.control_room_id,
                invite_socket: Arc::new(cfg.invite_socket),
                meetd_socket: Arc::new(cfg.meetd_socket),
            };

            let has_sync_token = client
                .state_store()
                .get_kv_data(StateStoreDataKey::SyncToken)
                .await?
                .is_some();
            if !has_sync_token {
                client
                    .sync_once(SyncSettings::default().filter(server_filter.clone()))
                    .await?;
            }
            client.add_event_handler_context(app);
            client.add_event_handler(handle_message);
            client.add_event_handler(handle_undecryptable);

            let mut terminate =
                tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())
                    .context("install SIGTERM handler")?;

            let sync_result = tokio::select! {
                result = client.sync(SyncSettings::default().filter(server_filter)) => Some(result),
                _ = tokio::signal::ctrl_c() => {
                    eprintln!("bot event=shutdown signal=SIGINT");
                    None
                }
                _ = terminate.recv() => {
                    eprintln!("bot event=shutdown signal=SIGTERM");
                    None
                }
            };
            if let Some(result) = sync_result {
                result?;
            }
            Ok(())
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_bot_commands_and_reports_invalid_inputs() {
        assert_eq!(parse_command("invite"), Some(Ok(Command::Invite)));
        assert_eq!(
            parse_command("call create Weekly"),
            Some(Ok(Command::CallCreate("Weekly")))
        );
        assert!(matches!(parse_command("call create"), Some(Err(_))));
        assert!(matches!(parse_command("call create   "), Some(Err(_))));
        assert!(matches!(
            parse_command("call create bad\nname"),
            Some(Err(_))
        ));
        assert_eq!(
            parse_command("call close AbCdEfGhIjKlMnOpQrStUv"),
            Some(Ok(Command::CallClose("AbCdEfGhIjKlMnOpQrStUv")))
        );
        assert!(matches!(parse_command("call close"), Some(Err(_))));
        assert!(matches!(parse_command("call close short"), Some(Err(_))));
        assert_eq!(parse_command("hello"), None);
    }
}
