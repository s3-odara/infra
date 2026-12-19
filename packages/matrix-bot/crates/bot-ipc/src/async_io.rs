use std::{
    io::{self, ErrorKind},
    path::Path,
    time::Duration,
};

use anyhow::{Context, Result, ensure};
use serde::{Serialize, de::DeserializeOwned};
use tokio::{
    io::{AsyncBufRead, AsyncBufReadExt, AsyncReadExt, AsyncWrite, AsyncWriteExt, BufReader},
    net::UnixStream,
};

/// The `max_bytes` limit includes the newline, if present.
pub async fn read_json_line_async<T: DeserializeOwned>(
    reader: &mut (impl AsyncBufRead + Unpin),
    max_bytes: usize,
) -> Result<T> {
    let mut buf = Vec::new();
    let n = reader
        .take((max_bytes + 1) as u64)
        .read_until(b'\n', &mut buf)
        .await
        .context("read IPC line")?;
    ensure!(n > 0, "unexpected EOF on IPC stream");
    ensure!(buf.len() <= max_bytes, "IPC message exceeded size limit");
    serde_json::from_slice(&buf).context("decode IPC JSON")
}

pub async fn write_json_line_async<T: Serialize>(
    writer: &mut (impl AsyncWrite + Unpin),
    value: &T,
) -> io::Result<()> {
    let mut encoded =
        serde_json::to_vec(value).map_err(|e| io::Error::new(ErrorKind::InvalidData, e))?;
    encoded.push(b'\n');
    writer.write_all(&encoded).await?;
    writer.flush().await
}

pub async fn send_json_rpc<Req: Serialize, Resp: DeserializeOwned>(
    socket_path: &Path,
    request: &Req,
    max_response_bytes: usize,
    timeout: Duration,
) -> Result<Resp> {
    tokio::time::timeout(timeout, async {
        let stream = UnixStream::connect(socket_path)
            .await
            .with_context(|| format!("connect to IPC socket {}", socket_path.display()))?;
        let (reader, mut writer) = stream.into_split();
        write_json_line_async(&mut writer, request)
            .await
            .context("write IPC request")?;
        writer.shutdown().await.context("shutdown IPC write half")?;

        let mut reader = BufReader::new(reader);
        read_json_line_async(&mut reader, max_response_bytes).await
    })
    .await
    .with_context(|| format!("IPC request to {} timed out", socket_path.display()))?
}

/// Read one JSON message without sending a request.
pub async fn recv_json_line<Resp: DeserializeOwned>(
    socket_path: &Path,
    max_response_bytes: usize,
    timeout: Duration,
) -> Result<Resp> {
    tokio::time::timeout(timeout, async {
        let stream = UnixStream::connect(socket_path)
            .await
            .with_context(|| format!("connect to IPC socket {}", socket_path.display()))?;
        let mut reader = BufReader::new(stream);
        read_json_line_async(&mut reader, max_response_bytes).await
    })
    .await
    .with_context(|| format!("IPC request to {} timed out", socket_path.display()))?
}
