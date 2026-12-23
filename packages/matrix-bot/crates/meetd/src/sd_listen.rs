#![allow(unsafe_code)]

use std::{
    env, io,
    os::{fd::FromRawFd, unix::net::UnixListener as StdUnixListener},
};

use anyhow::{Context, Result, ensure};

/// Adopt a single systemd socket-activated Unix listener (FD 3).
pub(crate) fn systemd_unix_listener() -> Result<StdUnixListener> {
    let pid: u32 = env::var("LISTEN_PID")
        .context("LISTEN_PID is not set (expected systemd socket activation)")?
        .parse()
        .context("invalid LISTEN_PID")?;
    ensure!(
        pid == std::process::id(),
        "LISTEN_PID ({pid}) does not match current PID ({})",
        std::process::id()
    );
    let fds: usize = env::var("LISTEN_FDS")
        .context("LISTEN_FDS is not set")?
        .parse()
        .context("invalid LISTEN_FDS")?;
    ensure!(fds == 1, "expected exactly 1 LISTEN_FDS, got {fds}");

    const SD_LISTEN_FDS_START: i32 = 3;
    // SAFETY: Setting FD_CLOEXEC on systemd's inherited listening socket FD 3.
    let rc = unsafe { libc::fcntl(SD_LISTEN_FDS_START, libc::F_SETFD, libc::FD_CLOEXEC) };
    if rc < 0 {
        return Err(io::Error::last_os_error()).context("set FD_CLOEXEC on LISTEN_FDS socket");
    }
    // SAFETY: systemd guarantees FD 3 is an open listening socket owned by this process.
    Ok(unsafe { StdUnixListener::from_raw_fd(SD_LISTEN_FDS_START) })
}
