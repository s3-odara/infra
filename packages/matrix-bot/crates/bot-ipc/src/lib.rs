#![forbid(unsafe_code)]

#[cfg(feature = "tokio")]
pub mod async_io;
pub mod invite;
pub mod landlock;
pub mod meet;
#[cfg(any(test, feature = "test-support"))]
pub mod test_support;

use std::{
    env, fs,
    io::{self, ErrorKind, Write},
    path::PathBuf,
    time::{SystemTime, UNIX_EPOCH},
};

use anyhow::{Context, Result, bail, ensure};
use serde::Serialize;

/// Current Unix timestamp in seconds.
pub fn now_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .expect("system clock is before the Unix epoch")
        .as_secs()
}

/// Current Unix timestamp in milliseconds.
pub fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .expect("system clock is before the Unix epoch")
        .as_millis()
        .try_into()
        .expect("Unix timestamp milliseconds overflow u64")
}

/// Read a secret from systemd's `CREDENTIALS_DIRECTORY/<name>`.
pub fn read_credential(name: &str) -> Result<String> {
    let dir = env::var("CREDENTIALS_DIRECTORY")
        .ok()
        .filter(|dir| !dir.is_empty())
        .map(PathBuf::from);
    let Some(dir) = dir else {
        bail!("CREDENTIALS_DIRECTORY (for {name}) is not set");
    };
    let path = dir.join(name);
    let raw = fs::read_to_string(&path)
        .with_context(|| format!("read credential {name} from {}", path.display()))?;
    let trimmed = raw.trim_end_matches(['\r', '\n']).to_owned();
    ensure!(
        !trimmed.is_empty() && !trimmed.contains('\r') && !trimmed.contains('\n'),
        "credential {name} is empty or contains invalid line breaks"
    );
    Ok(trimmed)
}

/// Write a single newline-delimited JSON message.
pub fn write_json_line<T: Serialize>(writer: &mut impl Write, value: &T) -> io::Result<()> {
    let mut encoded = serde_json::to_vec(value)
        .map_err(|e| io::Error::new(ErrorKind::InvalidData, e))?;
    encoded.push(b'\n');
    writer.write_all(&encoded)?;
    writer.flush()
}
