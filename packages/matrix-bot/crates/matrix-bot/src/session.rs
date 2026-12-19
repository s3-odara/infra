//! Startup checks around the SDK's normal persistent-store/session lifecycle.

use std::{
    collections::BTreeMap,
    fs,
    io::ErrorKind,
    path::{Path, PathBuf},
    time::Duration,
};

use anyhow::{Context, Result, bail, ensure};
use matrix_sdk::{
    Client, SqliteCryptoStore, SqliteStoreConfig,
    authentication::matrix::MatrixSession,
    config::SyncSettings,
    encryption::CrossSigningResetAuthType,
    ruma::{OwnedDeviceId, OwnedRoomId, OwnedUserId, serde::Raw},
};
use matrix_sdk_crypto::{
    CollectStrategy, DecryptionSettings, TrustRequirement, store::CryptoStore, types::DeviceKeys,
    vodozemac::olm::IdentityKeys,
};
use reqwest::header::{HeaderMap, HeaderName, HeaderValue};
use serde::Deserialize;
use serde_json::{Value, json};

const CRYPTO_DATABASE: &str = "matrix-sdk-crypto.sqlite3";

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum StartupMode {
    Restore,
    Initialize,
    JoinControlRoom(OwnedRoomId),
}

impl StartupMode {
    pub(crate) fn parse(args: &[String]) -> Result<Option<Self>> {
        match args {
            [] => Ok(Some(Self::Restore)),
            [arg] if arg == "--initialize-crypto-store" => Ok(Some(Self::Initialize)),
            [arg, room_id] if arg == "--join-control-room" => {
                let parsed: OwnedRoomId = room_id
                    .parse()
                    .context("invalid room_id for --join-control-room")?;
                Ok(Some(Self::JoinControlRoom(parsed)))
            }
            [arg] if arg == "--help" || arg == "-h" => Ok(None),
            _ => bail!(
                "usage: matrix-bot [--initialize-crypto-store | --join-control-room <room_id>]"
            ),
        }
    }
}

#[derive(Deserialize)]
struct WhoAmI {
    user_id: OwnedUserId,
    device_id: Option<OwnedDeviceId>,
    #[serde(default)]
    is_guest: bool,
}

#[derive(Deserialize)]
struct KeyQuery {
    device_keys: BTreeMap<OwnedUserId, BTreeMap<OwnedDeviceId, Raw<DeviceKeys>>>,
    #[serde(default)]
    failures: BTreeMap<String, Value>,
}

fn check_session(whoami: &WhoAmI, session: &MatrixSession) -> Result<()> {
    ensure!(
        whoami.user_id == session.meta.user_id
            && whoami.device_id.as_ref() == Some(&session.meta.device_id)
            && !whoami.is_guest,
        "access token does not belong to the configured dedicated bot device"
    );
    Ok(())
}

fn server_keys(response: &KeyQuery, session: &MatrixSession) -> Result<Option<IdentityKeys>> {
    ensure!(
        response.failures.is_empty(),
        "device-key query reported failures"
    );
    let Some(keys) = response
        .device_keys
        .get(&session.meta.user_id)
        .and_then(|devices| devices.get(&session.meta.device_id))
    else {
        return Ok(None);
    };
    // The SDK decodes key IDs and base64; do not duplicate its key parser.
    let keys = keys.deserialize().context("invalid device keys")?;
    ensure!(
        keys.user_id == session.meta.user_id && keys.device_id == session.meta.device_id,
        "device-key response names a different user or device"
    );
    Ok(Some(IdentityKeys {
        ed25519: keys.ed25519_key().context("missing Ed25519 key")?,
        curve25519: keys.curve25519_key().context("missing Curve25519 key")?,
    }))
}

async fn query_keys(
    http: &reqwest::Client,
    homeserver: &str,
    session: &MatrixSession,
) -> Result<Option<IdentityKeys>> {
    let body = json!({
        "device_keys": {session.meta.user_id.as_str(): [session.meta.device_id.as_str()]}
    });
    let response = http
        .post(format!("{homeserver}/_matrix/client/v3/keys/query"))
        .bearer_auth(&session.tokens.access_token)
        .json(&body)
        .send()
        .await?
        .error_for_status()?
        .json::<KeyQuery>()
        .await?;
    server_keys(&response, session)
}

fn check_keys(local: &IdentityKeys, server: &IdentityKeys) -> Result<()> {
    ensure!(
        local == server,
        "bot identity keys do not match the server; preserve the original store"
    );
    Ok(())
}

fn existing_crypto_database(path: &Path) -> Result<bool> {
    match fs::metadata(path.join(CRYPTO_DATABASE)) {
        Ok(metadata) => {
            ensure!(
                metadata.is_file() && metadata.len() > 0,
                "crypto database is empty or not a regular file"
            );
            Ok(true)
        }
        Err(error) if error.kind() == ErrorKind::NotFound => Ok(false),
        Err(error) => Err(error).context("inspect crypto database"),
    }
}

fn fresh_store_directory(path: &Path) -> Result<bool> {
    match fs::read_dir(path) {
        Ok(mut entries) => Ok(entries.next().transpose()?.is_none()),
        Err(error) if error.kind() == ErrorKind::NotFound => Ok(true),
        Err(error) => Err(error).context("inspect store directory"),
    }
}

pub(crate) struct PreparedSession {
    mode: StartupMode,
    store_path: PathBuf,
    store_config: SqliteStoreConfig,
    sdk_http: reqwest::Client,
}

impl PreparedSession {
    /// Build the SDK HTTP client and SQLite pool config (probing CPU count via
    /// `num_cpus`) before Landlock confinement.
    pub(crate) fn prepare(mode: StartupMode, store_path: PathBuf) -> Result<Self> {
        let mut builder = reqwest::Client::builder()
            .no_proxy()
            .no_gzip()
            .redirect(reqwest::redirect::Policy::none())
            .timeout(Duration::from_secs(120));
        if mode == StartupMode::Initialize {
            // Tuwunel uses rightmost_x_forwarded_for for password UIAA; direct localhost calls need this header.
            let mut headers = HeaderMap::new();
            headers.insert(
                HeaderName::from_static("x-forwarded-for"),
                HeaderValue::from_static("127.0.0.1"),
            );
            builder = builder.default_headers(headers);
        }
        let store_config = SqliteStoreConfig::new(&store_path);
        Ok(Self {
            mode,
            store_path,
            store_config,
            sdk_http: builder.build()?,
        })
    }

    async fn check_store(
        &self,
        session: &MatrixSession,
        server: Option<&IdentityKeys>,
    ) -> Result<()> {
        if !existing_crypto_database(&self.store_path)? {
            ensure!(
                self.mode == StartupMode::Initialize && server.is_none(),
                "existing device requires its original crypto database"
            );
            ensure!(
                fresh_store_directory(&self.store_path)?,
                "initialization requires a fresh store directory"
            );
            return Ok(()); // Only the SDK, during explicit initialization, creates it.
        }
        ensure!(
            self.mode == StartupMode::Initialize || server.is_some(),
            "server device has no registered keys"
        );
        // restore_session creates an account if missing, so inspect it first.
        let store = SqliteCryptoStore::open_with_config(&self.store_config).await?;
        let account = store
            .load_account()
            .await?
            .context("saved crypto account is missing; refusing to generate replacement keys")?;
        ensure!(
            account.user_id() == session.meta.user_id
                && account.device_id() == session.meta.device_id,
            "crypto account belongs to a different user or device"
        );
        if let Some(server) = server {
            check_keys(&account.identity_keys(), server)?;
        }
        Ok(())
    }

    async fn open_guarded(
        self,
        http: &reqwest::Client,
        homeserver: &str,
        session: MatrixSession,
    ) -> Result<Client> {
        ensure!(
            self.mode == StartupMode::Initialize || existing_crypto_database(&self.store_path)?,
            "crypto database is missing; restore the original store"
        );
        let whoami = http
            .get(format!("{homeserver}/_matrix/client/v3/account/whoami"))
            .bearer_auth(&session.tokens.access_token)
            .send()
            .await?
            .error_for_status()?
            .json::<WhoAmI>()
            .await?;
        check_session(&whoami, &session)?;
        let mut server = query_keys(http, homeserver, &session).await?;
        self.check_store(&session, server.as_ref()).await?;

        let mode = self.mode.clone();
        // Let the SDK configure all stores and their locks, using the inspected path.
        let client = Client::builder()
            .homeserver_url(homeserver)
            .sqlite_store_with_config_and_cache_path(self.store_config, None::<&Path>)
            .http_client(self.sdk_http)
            .with_decryption_settings(DecryptionSettings {
                sender_device_trust_requirement: TrustRequirement::CrossSigned,
            })
            .with_room_key_recipient_strategy(CollectStrategy::IdentityBasedStrategy)
            .build()
            .await?;
        client.restore_session(session.clone()).await?;
        if mode == StartupMode::Initialize && server.is_none() {
            // Initial key upload only; application handlers are not registered yet.
            tokio::time::timeout(
                Duration::from_secs(60),
                client.sync_once(SyncSettings::default().timeout(Duration::ZERO)),
            )
            .await
            .context("crypto initialization timed out; preserve this store before retrying")??;
            server = query_keys(http, homeserver, &session).await?;
        }
        let keys = server.context("server device keys are missing after initialization")?;
        // Check the actual SDK account against the snapshot, without another query.
        let encryption = client.encryption();
        ensure!(
            encryption.ed25519_key().await == Some(keys.ed25519.to_base64())
                && encryption.curve25519_key().await == Some(keys.curve25519),
            "restored identity keys do not match the server; preserve the original store"
        );
        Ok(client)
    }

    pub(crate) async fn restore(
        self,
        http: &reqwest::Client,
        homeserver: &str,
        session: MatrixSession,
    ) -> Result<Client> {
        ensure!(
            matches!(
                self.mode,
                StartupMode::Restore | StartupMode::JoinControlRoom(_)
            ),
            "PreparedSession was not prepared for Restore"
        );
        self.open_guarded(http, homeserver, session).await
    }

    pub(crate) async fn initialize(
        self,
        http: &reqwest::Client,
        homeserver: &str,
        session: MatrixSession,
        read_password: impl FnOnce() -> Result<String>,
    ) -> Result<()> {
        ensure!(
            self.mode == StartupMode::Initialize,
            "PreparedSession was not prepared for Initialize"
        );
        let client = self.open_guarded(http, homeserver, session).await?;
        bootstrap_cross_signing(&client, read_password).await
    }
}

async fn bootstrap_cross_signing(
    client: &Client,
    read_password: impl FnOnce() -> Result<String>,
) -> Result<()> {
    if is_own_device_verified(client).await? {
        return Ok(());
    }
    let user_id = client.user_id().context("client session has no user_id")?;
    let encryption = client.encryption();
    encryption.request_user_identity(user_id).await?;
    if is_own_device_verified(client).await? {
        return Ok(());
    }
    if let Some(handle) = encryption
        .reset_cross_signing()
        .await
        .context("start cross-signing bootstrap")?
    {
        let CrossSigningResetAuthType::Uiaa(uiaa) = handle.auth_type() else {
            bail!("unsupported cross-signing authentication method");
        };
        handle
            .auth(uiaa.as_password_auth_data(user_id.to_owned().into(), read_password()?))
            .await
            .context("upload cross-signing keys with password authentication")?;
    }
    ensure!(
        is_own_device_verified(client).await?,
        "bot device is not verified by its own cross-signing identity"
    );
    Ok(())
}

async fn is_own_device_verified(client: &Client) -> Result<bool> {
    let user_id = client.user_id().context("client session has no user_id")?;
    let encryption = client.encryption();
    let identity_verified = encryption
        .get_user_identity(user_id)
        .await?
        .is_some_and(|identity| identity.is_verified());
    let device_signed = encryption
        .get_own_device()
        .await?
        .is_some_and(|device| device.is_cross_signed_by_owner());
    Ok(identity_verified && device_signed)
}

#[cfg(test)]
mod tests;
