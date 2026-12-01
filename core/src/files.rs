use std::{
    collections::{BTreeMap, HashMap},
    future::pending,
    io,
    path::PathBuf,
    sync::{
        atomic::{AtomicBool, AtomicU64, Ordering},
        Arc,
    },
    time::Duration,
};
use tokio::{
    fs::File,
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt},
    sync::{mpsc, oneshot, watch},
    task::JoinHandle,
    time::{timeout, Instant},
};
use ts_bookkeeping::messages::c2s::{
    OutCreateDirectoryPart, OutDeleteFilePart, OutFileListRequestPart, OutInitDownloadPart,
    OutInitUploadPart, OutRenameFilePart,
};
use tsclientlib::{prelude::*, ChannelId, Connection, InMessage, MessageHandle, StreamItem};

#[derive(Clone, uniffi::Record)]
pub struct RemoteChannelFile {
    pub name: String,
    pub size: u64,
    pub directory: bool,
    pub modified_at: i64,
}
#[derive(uniffi::Record)]
pub struct ChannelFileResult {
    pub entries: Vec<RemoteChannelFile>,
    pub error: Option<String>,
}
type Outcome = Result<Vec<RemoteChannelFile>, String>;
impl From<Outcome> for ChannelFileResult {
    fn from(result: Outcome) -> Self {
        match result {
            Ok(entries) => Self {
                entries,
                error: None,
            },
            Err(error) => Self {
                entries: Vec::new(),
                error: Some(error),
            },
        }
    }
}

#[derive(uniffi::Object)]
pub struct ChannelFileJob {
    channel: u64,
    password: String,
    generation: u64,
    sender: mpsc::Sender<Request>,
    cancel: watch::Sender<bool>,
    progress: Arc<Progress>,
}
pub(crate) fn job(
    channel: u64,
    password: String,
    generation: u64,
    sender: mpsc::Sender<Request>,
) -> Arc<ChannelFileJob> {
    Arc::new(ChannelFileJob {
        channel,
        password,
        generation,
        sender,
        cancel: watch::channel(false).0,
        progress: Default::default(),
    })
}
#[derive(Default)]
struct Progress {
    download_created: AtomicBool,
    bytes: AtomicU64,
    total: AtomicU64,
}

enum Operation {
    List,
    CreateDirectory,
    Rename(String),
    Delete,
    Upload(std::fs::File, u64, bool),
    Download(DownloadTarget),
}

#[derive(Clone)]
struct DownloadTarget {
    path: PathBuf,
    expected_size: Option<u64>,
    maximum_size: Option<u64>,
}

impl DownloadTarget {
    fn fresh(path: PathBuf) -> Self {
        Self {
            path,
            expected_size: None,
            maximum_size: None,
        }
    }
}
impl Operation {
    fn is_mutation(&self) -> bool {
        matches!(self, Self::CreateDirectory | Self::Rename(_) | Self::Delete)
    }

    fn is_server_image(&self) -> bool {
        matches!(self, Self::Download(target) if target.maximum_size.is_some())
    }
}

pub(crate) struct Request {
    channel: u64,
    password: String,
    generation: u64,
    path: String,
    op: Operation,
    cancel: watch::Receiver<bool>,
    reply: oneshot::Sender<Outcome>,
    progress: Arc<Progress>,
    download_attempts: u8,
}
fn safe_component(name: &str) -> bool {
    !name.is_empty()
        && name != "."
        && name != ".."
        && !name.contains(['/', '\\'])
        && !name.chars().any(char::is_control)
}
fn safe_path(path: &str) -> bool {
    path.strip_prefix('/')
        .is_some_and(|rest| rest.split('/').all(safe_component))
}
impl ChannelFileJob {
    async fn request(&self, path: String, op: Operation) -> ChannelFileResult {
        if !(path == "/" && matches!(op, Operation::List) || safe_path(&path)) {
            return Err("Invalid remote path".into()).into();
        }
        let (reply, rx) = oneshot::channel();
        let request = Request {
            channel: self.channel,
            password: self.password.clone(),
            generation: self.generation,
            path,
            op,
            cancel: self.cancel.subscribe(),
            progress: self.progress.clone(),
            download_attempts: 0,
            reply,
        };
        if self.sender.try_send(request).is_err() {
            return Err("File service unavailable".into()).into();
        }
        rx.await
            .unwrap_or_else(|_| Err("Connection interrupted".into()))
            .into()
    }
}
#[uniffi::export]
impl ChannelFileJob {
    pub fn transferred_fraction(&self) -> Option<f64> {
        let total = self.progress.total.load(Ordering::Relaxed);
        (total > 0).then(|| self.progress.bytes.load(Ordering::Relaxed) as f64 / total as f64)
    }
    pub fn cancel(&self) {
        self.cancel.send_replace(true);
    }
    pub async fn list_files(&self, path: String) -> ChannelFileResult {
        self.request(path, Operation::List).await
    }
    pub async fn create_directory(&self, parent: String, name: String) -> ChannelFileResult {
        if !safe_component(&name) {
            return Err("Invalid file name".into()).into();
        }
        if parent != "/" && !safe_path(&parent) {
            return Err("Invalid remote path".into()).into();
        }
        let path = if parent == "/" {
            format!("/{name}")
        } else {
            format!("{parent}/{name}")
        };
        self.request(path, Operation::CreateDirectory).await
    }
    pub async fn rename(&self, path: String, name: String) -> ChannelFileResult {
        if !safe_component(&name) {
            return Err("Invalid file name".into()).into();
        }
        self.request(path, Operation::Rename(name)).await
    }
    pub async fn delete(&self, path: String) -> ChannelFileResult {
        self.request(path, Operation::Delete).await
    }
    pub async fn download(&self, path: String, destination: String) -> ChannelFileResult {
        self.request(
            path,
            Operation::Download(DownloadTarget::fresh(destination.into())),
        )
        .await
    }
    pub async fn download_resuming(
        &self,
        path: String,
        destination: String,
        expected_size: u64,
    ) -> ChannelFileResult {
        self.request(
            path,
            Operation::Download(DownloadTarget {
                path: destination.into(),
                expected_size: Some(expected_size),
                maximum_size: None,
            }),
        )
        .await
    }

    pub async fn download_server_icon(&self, icon_id: u32, destination: String) -> ChannelFileResult {
        if self.channel != 0 || icon_id == 0 {
            return Err("Invalid server icon".into()).into();
        }
        self.download_server_image(format!("/icon_{icon_id}"), destination, 64 * 1024)
            .await
    }

    pub async fn download_avatar(&self, uid: String, destination: String) -> ChannelFileResult {
        use base64::Engine as _;
        let Ok(bytes) = base64::engine::general_purpose::STANDARD.decode(uid.as_bytes()) else {
            return Err("Invalid avatar identity".into()).into();
        };
        if self.channel != 0 || bytes.len() != 20 {
            return Err("Invalid avatar identity".into()).into();
        }
        let uid = tsproto_types::Uid::from_bytes(&bytes);
        self.download_server_image(
            format!("/avatar_{}", uid.as_avatar()),
            destination,
            1024 * 1024,
        )
        .await
    }
    pub async fn upload(&self, path: String, source: String) -> ChannelFileResult {
        let input = std::fs::File::open(source).and_then(|f| {
            let meta = f.metadata()?;
            if !meta.is_file() {
                return Err(io::Error::other("Select a regular file"));
            }
            Ok((f, meta.len()))
        });
        match input {
            Ok((file, size)) => self.request(path, Operation::Upload(file, size, false)).await,
            Err(e) => Err(e.to_string()).into(),
        }
    }

    pub async fn upload_avatar(&self, source: String) -> ChannelFileResult {
        if self.channel != 0 {
            return Err("Invalid avatar destination".into()).into();
        }
        let input = std::fs::File::open(source).and_then(|file| {
            let metadata = file.metadata()?;
            if !metadata.is_file() || !(1..=1024 * 1024).contains(&metadata.len()) {
                return Err(io::Error::other("Invalid avatar image size"));
            }
            Ok((file, metadata.len()))
        });
        match input {
            Ok((file, size)) => self
                .request("/avatar_".into(), Operation::Upload(file, size, true))
                .await,
            Err(error) => Err(error.to_string()).into(),
        }
    }

    pub async fn remove_avatar(&self) -> ChannelFileResult {
        if self.channel != 0 {
            return Err("Invalid avatar destination".into()).into();
        }
        self.request("/avatar_".into(), Operation::Delete).await
    }

    pub async fn upload_server_icon(&self, icon_id: u32, source: String) -> ChannelFileResult {
        if self.channel != 0 || icon_id == 0 {
            return Err("Invalid server icon".into()).into();
        }
        self.upload(format!("/icon_{icon_id}"), source).await
    }
}

impl ChannelFileJob {
    async fn download_server_image(
        &self,
        path: String,
        destination: String,
        maximum_size: u64,
    ) -> ChannelFileResult {
        self.request(
            path,
            Operation::Download(DownloadTarget {
                path: destination.into(),
                expected_size: None,
                maximum_size: Some(maximum_size),
            }),
        )
        .await
    }
}

struct Active {
    request: Request,
    command: MessageHandle,
    id: u16,
    rows: BTreeMap<String, RemoteChannelFile>,
    deadline: Instant,
    copy: Option<JoinHandle<io::Result<()>>>,
    upload_confirmed: watch::Sender<bool>,
    interrupted: watch::Sender<bool>,
}
impl Drop for Worker {
    fn drop(&mut self) {
        if let Some(copy) = self.active.as_mut().and_then(|a| a.copy.take()) {
            copy.abort()
        }
    }
}
#[derive(Default)]
pub(crate) struct Worker {
    active: Option<Active>,
    suspended: Option<Request>,
    server_key: Option<String>,
    next_id: u16,
    // The finish notification has only channel and path. Drain an abandoned list
    // before allowing another request for that same directory.
    abandoned: HashMap<(u64, String), MessageHandle>,
}
impl Worker {
    pub(crate) fn start(&mut self, r: Request, con: &mut Connection, ready: bool, generation: u64) {
        if ready
            && generation == r.generation
            && !*r.cancel.borrow()
            && !r.op.is_server_image()
            && self.active.as_ref().is_some_and(|active| active.request.op.is_server_image())
        {
            self.finish(Err("File operation took priority over the server image".into()));
        }
        if self
            .active
            .as_ref()
            .is_some_and(|a| *a.request.cancel.borrow() && !a.copying_download())
        {
            self.abandon_list();
            self.finish(Err("Cancelled".into()));
        }
        let result = (|| {
            if self.active.is_some() || self.suspended.is_some() {
                return Err("Another file operation is in progress".into());
            }
            if !ready || generation != r.generation {
                return Err("Connection interrupted".into());
            }
            if *r.cancel.borrow() {
                return Err("Cancelled".into());
            }
            if matches!(r.op, Operation::List)
                && self.abandoned.contains_key(&(r.channel, r.path.clone()))
            {
                return Err(
                    "The previous directory request is still pending. Retry or reconnect.".into(),
                );
            }
            let channel_id = ChannelId(r.channel);
            let channel_password: std::borrow::Cow<'_, str> = if r.password.is_empty() {
                String::new()
            } else {
                tsproto_types::crypto::encode_password(r.password.as_bytes())
            }
            .into();
            let name = r.path.as_str().into();
            self.next_id = self.next_id.wrapping_add(1);
            let client_filetransfer_id = self.next_id;
            match &r.op {
                Operation::List => OutFileListRequestPart {
                    channel_id,
                    channel_password,
                    path: name,
                }
                .send_with_result(con),
                Operation::CreateDirectory => OutCreateDirectoryPart {
                    channel_id,
                    channel_password,
                    directory_name: name,
                }
                .send_with_result(con),
                Operation::Rename(new_leaf) => {
                    let (parent, _) = r.path.rsplit_once('/').expect("validated absolute path");
                    let new_path = format!("{parent}/{new_leaf}");
                    OutRenameFilePart {
                        channel_id,
                        target_channel_id: Some(channel_id),
                        target_channel_password: Some(channel_password.clone()),
                        channel_password,
                        old_name: name,
                        new_name: new_path.as_str().into(),
                    }
                    .send_with_result(con)
                }
                Operation::Delete => OutDeleteFilePart {
                    channel_id,
                    channel_password,
                    name,
                }
                .send_with_result(con),
                Operation::Upload(_, size, overwrite) => OutInitUploadPart {
                    channel_id,
                    channel_password,
                    name,
                    client_filetransfer_id,
                    size: *size,
                    overwrite: *overwrite,
                    resume: false,
                    protocol: 1,
                }
                .send_with_result(con),
                Operation::Download(_) => OutInitDownloadPart {
                    channel_id,
                    channel_password,
                    name,
                    client_filetransfer_id,
                    seek_position: 0,
                    protocol: 1,
                }
                .send_with_result(con),
            }
            .map_err(|e| e.to_string())
        })();
        match result {
            Ok(command) => {
                if r.download_attempts == 0 {
                    r.progress.bytes.store(0, Ordering::Relaxed);
                    r.progress.total.store(0, Ordering::Relaxed);
                    r.progress.download_created.store(false, Ordering::Relaxed);
                }
                // A failed data socket can lead the control disconnect event.
                let negotiation_timeout = if r.op.is_server_image() {
                    5
                } else if r.download_attempts == 0 {
                    20
                } else {
                    40
                };
                self.active = Some(Active {
                    request: r,
                    command,
                    id: self.next_id,
                    rows: Default::default(),
                    deadline: Instant::now() + Duration::from_secs(negotiation_timeout),
                    copy: None,
                    upload_confirmed: watch::channel(false).0,
                    interrupted: watch::channel(false).0,
                })
            }
            Err(e) => {
                let _ = r.reply.send(Err(e));
            }
        }
    }
    fn abandon_list(&mut self) {
        if let Some(active) = &self.active {
            if matches!(active.request.op, Operation::List) {
                self.abandoned.insert(
                    (active.request.channel, active.request.path.clone()),
                    active.command,
                );
            }
        }
    }
    pub(crate) fn disconnected(&mut self) {
        self.abandoned.clear();
        let Some(a) = &mut self.active else { return };
        if a.request.op.is_server_image() {
            self.finish(Err("Connection interrupted".into()));
        } else if matches!(a.request.op, Operation::Download(_)) {
            a.interrupted.send_replace(true);
            if a.copy.is_none() {
                self.suspend_download();
            }
        } else {
            self.finish(Err("Connection interrupted".into()));
        }
    }

    fn suspend_download(&mut self) {
        let mut a = self.active.take().expect("active download");
        if a.request.op.is_server_image() {
            let _ = a.request.reply.send(Err("Server image transfer interrupted".into()));
            return;
        }
        if a.request.download_attempts < 2 {
            a.request.download_attempts += 1;
            self.suspended = Some(a.request);
        } else {
            let _ = a
                .request
                .reply
                .send(Err("Download interrupted after retrying".into()));
        }
    }

    pub(crate) fn set_server_key(&mut self, key: &str) {
        if self
            .server_key
            .as_deref()
            .is_some_and(|previous| previous != key)
        {
            self.finish(Err("Server changed during file transfer".into()));
            if let Some(request) = self.suspended.take() {
                let _ = request
                    .reply
                    .send(Err("Server changed during file transfer".into()));
            }
        }
        self.server_key = Some(key.into());
    }

    pub(crate) fn resume(&mut self, con: &mut Connection, generation: u64) {
        if let Some(mut request) = self.suspended.take() {
            request.generation = generation;
            self.start(request, con, true, generation);
        }
    }

    fn finish(&mut self, result: Outcome) {
        if let Some(mut a) = self.active.take() {
            if let Some(copy) = a.copy.take() {
                copy.abort();
            }
            let _ = a.request.reply.send(result);
        }
    }
    pub(crate) async fn poll(&mut self) {
        if let Some(request) = &mut self.suspended {
            let _ = request.cancel.wait_for(|cancelled| *cancelled).await;
            if let Some(request) = self.suspended.take() {
                let _ = request.reply.send(Err("Cancelled".into()));
            }
            return;
        }
        let Some(a) = &mut self.active else {
            return pending().await;
        };
        let copying_download = a.copying_download();
        let cancel = async {
            let _ = a.request.cancel.wait_for(|cancelled| *cancelled).await;
        };
        let result = tokio::select! {
            biased;
            _ = cancel, if !copying_download => Err(io::Error::other("Cancelled")),
            _ = tokio::time::sleep_until(a.deadline), if a.copy.is_none() =>
                Err(io::Error::other("File request timed out")),
            res = async { a.copy.as_mut().unwrap().await }, if a.copy.is_some() =>
                res.map_err(io::Error::other).and_then(|result| result),
        };
        if result.as_ref().is_err_and(|error| {
            error
                .get_ref()
                .is_some_and(|source| source.is::<DownloadInterrupted>())
        }) {
            self.suspend_download();
            return;
        }
        let result = result.map(|()| vec![]).map_err(|error| error.to_string());
        if result.is_err() {
            self.abandon_list();
        }
        self.finish(result);
    }
    pub(crate) fn observe(&mut self, event: StreamItem) -> Option<StreamItem> {
        match &event {
            StreamItem::MessageEvent(InMessage::FileListFinished(msg)) => {
                for row in msg.iter() {
                    self.abandoned.remove(&(row.channel_id.0, row.path.clone()));
                }
            }
            StreamItem::MessageResult(h, Err(_)) => self.abandoned.retain(|_, old| old != h),
            _ => {}
        }
        let Some(a) = &mut self.active else {
            return Some(event);
        };
        if *a.interrupted.borrow() {
            return Some(event);
        }
        match event {
            StreamItem::MessageResult(h, result) if h == a.command => {
                if let Err(e) = result {
                    if matches!(a.request.op, Operation::List)
                        && e.error == tsclientlib::TsError::DatabaseEmptyResult
                    {
                        self.finish(Ok(vec![]));
                    } else {
                        self.finish(Err(e.to_string()));
                    }
                } else if a.request.op.is_mutation() {
                    self.finish(Ok(vec![]));
                }
            }
            StreamItem::MessageEvent(InMessage::FileList(msg))
                if matches!(a.request.op, Operation::List) =>
            {
                if msg.return_code.as_ref().is_none_or(|code| {
                    code.rsplit(':').next().and_then(|v| v.parse::<u16>().ok()) == Some(a.command.0)
                }) {
                    for row in msg.iter().filter(|r| {
                        r.channel_id.0 == a.request.channel
                            && r.path == a.request.path
                            && safe_component(&r.name)
                    }) {
                        a.rows.insert(
                            row.name.clone(),
                            RemoteChannelFile {
                                name: row.name.clone(),
                                size: row.size,
                                directory: !row.is_file,
                                modified_at: row.date_time.unix_timestamp(),
                            },
                        );
                    }
                }
            }
            StreamItem::MessageEvent(InMessage::FileListFinished(msg))
                if matches!(a.request.op, Operation::List) =>
            {
                if msg
                    .iter()
                    .any(|r| r.channel_id.0 == a.request.channel && r.path == a.request.path)
                {
                    let rows = std::mem::take(&mut a.rows);
                    self.finish(Ok(rows.into_values().collect()));
                }
            }
            StreamItem::FiletransferFailed(id, error)
                if id.0 == a.id
                    && matches!(a.request.op, Operation::Upload(..) | Operation::Download(_)) =>
            {
                if matches!(&error, tsclientlib::Error::CommandError(e) if e.error==tsclientlib::TsError::FileTransferComplete)
                {
                    a.upload_confirmed.send_replace(true);
                } else if matches!(a.request.op, Operation::Download(_))
                    && matches!(error, tsclientlib::Error::FiletransferIo(_))
                    && a.copy.is_none()
                {
                    self.suspend_download();
                } else {
                    self.finish(Err(error.to_string()));
                }
            }
            StreamItem::FileUpload(id, result) if id.0 == a.id => {
                if let Operation::Upload(file, size, _) = &a.request.op {
                    if result.seek_position != 0 {
                        self.finish(Err("Unexpected upload offset".into()));
                        return None;
                    }
                    match file.try_clone() {
                        Ok(f) => {
                            let size = *size;
                            let progress = a.request.progress.clone();
                            let confirmed = a.upload_confirmed.subscribe();
                            a.copy = Some(tokio::spawn(async move {
                                let mut socket = result.stream;
                                stream_exact(File::from_std(f), &mut socket, size, &progress)
                                    .await?;
                                confirm_upload(confirmed, async {
                                    let mut response = [0; 1];
                                    match socket.read(&mut response).await? {
                                        0 => Ok(()),
                                        _ => Err(io::Error::other("Unexpected upload response")),
                                    }
                                })
                                .await
                            }));
                        }
                        Err(e) => self.finish(Err(e.to_string())),
                    }
                }
            }
            StreamItem::FileDownload(id, result) if id.0 == a.id && a.copy.is_none() => {
                if let Operation::Download(target) = &a.request.op {
                    let target = target.clone();
                    let progress = a.request.progress.clone();
                    let interrupted = a.interrupted.subscribe();
                    let cancel = a.request.cancel.clone();
                    a.copy = Some(tokio::spawn(async move {
                        copy_download(
                            target,
                            result.stream,
                            result.size,
                            &progress,
                            interrupted,
                            cancel,
                        )
                        .await
                    }));
                }
            }
            other => return Some(other),
        }
        None
    }
}

impl Active {
    fn copying_download(&self) -> bool {
        self.copy.is_some() && matches!(self.request.op, Operation::Download(_))
    }
}

#[derive(Debug)]
struct DownloadInterrupted;

impl std::fmt::Display for DownloadInterrupted {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Download interrupted")
    }
}
impl std::error::Error for DownloadInterrupted {}

async fn copy_download(
    target: DownloadTarget,
    mut stream: impl AsyncRead + Unpin,
    size: u64,
    progress: &Progress,
    mut interrupted: watch::Receiver<bool>,
    mut cancel: watch::Receiver<bool>,
) -> io::Result<()> {
    if target.maximum_size.is_some_and(|maximum| size == 0 || size > maximum) {
        return Err(io::Error::other("Server image has an invalid size"));
    }
    if target
        .expected_size
        .is_some_and(|expected| expected != size)
    {
        return Err(io::Error::other("Remote file changed during download"));
    }
    let opened_before = progress.download_created.load(Ordering::Relaxed);
    let mut options = File::options();
    options.read(true).write(true);
    let mut file = match options.create_new(!opened_before).open(&target.path).await {
        Err(error)
            if !opened_before
                && target.expected_size.is_some()
                && error.kind() == io::ErrorKind::AlreadyExists =>
        {
            if !tokio::fs::symlink_metadata(&target.path).await?.is_file() {
                return Err(io::Error::other("Local partial download changed"));
            }
            options.create_new(false).open(&target.path).await?
        }
        result => result?,
    };
    let length = file.metadata().await?.len();
    let offset = if !opened_before && target.expected_size.is_some() {
        length
    } else {
        progress.bytes.load(Ordering::Relaxed)
    };
    progress.download_created.store(true, Ordering::Relaxed);
    if length != offset || offset > size {
        return Err(io::Error::other("Local partial download changed"));
    }
    if opened_before && offset > 0 && size != progress.total.load(Ordering::Relaxed) {
        return Err(io::Error::other("Remote file changed during download"));
    }
    progress.bytes.store(offset, Ordering::Relaxed);
    progress.total.store(size, Ordering::Relaxed);

    // TS3 does not give an immutable version token or digest for a seek.
    // Verify the saved prefix and read the suffix from that same TCP stream.
    let mut position = 0;
    let mut bytes = vec![0; 64 * 1024];
    let mut saved = vec![0; bytes.len()];
    while position < size {
        let boundary = if position < offset { offset } else { size };
        let count = (boundary - position).min(bytes.len() as u64) as usize;
        let read = tokio::select! {
            biased;
            _ = cancel.wait_for(|value| *value) => Err(io::Error::other("Cancelled")),
            _ = interrupted.wait_for(|value| *value) => Err(io::Error::other(DownloadInterrupted)),
            result = timeout(Duration::from_secs(30), stream.read(&mut bytes[..count])) => {
                match result {
                    Ok(Ok(count)) if count > 0 => Ok(count),
                    _ => Err(io::Error::other(DownloadInterrupted)),
                }
            }
        };
        let count = match read {
            Ok(count) => count,
            Err(error) => {
                file.flush().await?;
                return Err(error);
            }
        };
        if position < offset {
            file.read_exact(&mut saved[..count]).await?;
            if saved[..count] != bytes[..count] {
                return Err(io::Error::other("Remote file changed during download"));
            }
        } else {
            // Finish the local write before honoring a control disconnect.
            file.write_all(&bytes[..count]).await?;
            progress.bytes.fetch_add(count as u64, Ordering::Relaxed);
        }
        position += count as u64;
    }
    timeout(Duration::from_secs(30), file.shutdown()).await??;
    if target.expected_size.is_some() {
        file.sync_all().await?;
    }
    Ok(())
}

// TeamSpeak sends the completion on the control connection independently of
// the file socket. An orderly EOF also works with servers that omit the status.
async fn confirm_upload(
    mut confirmed: watch::Receiver<bool>,
    close_socket: impl std::future::Future<Output = io::Result<()>>,
) -> io::Result<()> {
    let deadline = Instant::now() + Duration::from_secs(30);
    let acknowledgement = async {
        confirmed
            .wait_for(|value| *value)
            .await
            .map(|_| ())
            .map_err(|_| io::Error::other("Connection interrupted"))
    };
    tokio::pin!(acknowledgement);
    tokio::select! {
        result = &mut acknowledgement => result,
        result = close_socket => match result {
            Err(error) if matches!(error.kind(), io::ErrorKind::ConnectionReset | io::ErrorKind::BrokenPipe | io::ErrorKind::NotConnected) => {
                // A reset after all writes does not tell us whether the server
                // committed the file. Only its matching status can resolve it.
                tokio::time::timeout_at(deadline, acknowledgement).await.unwrap_or(Err(error))
            }
            other => other,
        },
        _ = tokio::time::sleep_until(deadline) => Err(io::ErrorKind::TimedOut.into()),
    }
}

async fn stream_exact(
    mut reader: impl AsyncRead + Unpin,
    mut writer: impl AsyncWrite + Unpin,
    mut remaining: u64,
    progress: &Progress,
) -> io::Result<()> {
    progress.total.store(remaining, Ordering::Relaxed);
    let mut buf = vec![0; 64 * 1024];
    let idle = Duration::from_secs(30);
    while remaining > 0 {
        let limit = remaining.min(buf.len() as u64) as usize;
        let count = timeout(idle, reader.read(&mut buf[..limit])).await??;
        if count == 0 {
            return Err(io::ErrorKind::UnexpectedEof.into());
        }
        timeout(idle, writer.write_all(&buf[..count])).await??;
        remaining -= count as u64;
        progress.bytes.fetch_add(count as u64, Ordering::Relaxed);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn remote_names_are_single_components() {
        for name in ["", ".", "..", "../secret", "a/b", "a\\b", "a\0b"] {
            assert!(!safe_component(name));
        }
        assert!(safe_component("音频 01.opus"));
    }

    #[tokio::test]
    async fn copy_checks_length_and_reports_progress() {
        let bytes = vec![0x35; 200_000];
        let mut destination = Vec::new();
        let progress = Progress::default();
        stream_exact(
            bytes.as_slice(),
            &mut destination,
            bytes.len() as u64,
            &progress,
        )
        .await
        .unwrap();
        assert_eq!(destination, bytes);
        assert_eq!(progress.bytes.load(Ordering::Relaxed), 200_000);
        assert_eq!(
            stream_exact(&b"short"[..], tokio::io::sink(), 6, &Progress::default())
                .await
                .unwrap_err()
                .kind(),
            io::ErrorKind::UnexpectedEof
        );
    }
    fn active(op: Operation) -> (Worker, watch::Sender<bool>, oneshot::Receiver<Outcome>) {
        let (cancel, cancel_rx) = watch::channel(false);
        let (reply, rx) = oneshot::channel();
        let request = Request {
            channel: 3,
            path: "/".into(),
            generation: 0,
            password: String::new(),
            op,
            cancel: cancel_rx,
            reply,
            progress: Default::default(),
            download_attempts: 0,
        };
        let worker = Worker {
            active: Some(Active {
                request,
                command: MessageHandle(7),
                id: 42,
                rows: Default::default(),
                deadline: Instant::now() + Duration::from_secs(5),
                copy: None,
                upload_confirmed: watch::channel(false).0,
                interrupted: watch::channel(false).0,
            }),
            suspended: None,
            server_key: None,
            next_id: 42,
            abandoned: Default::default(),
        };
        (worker, cancel, rx)
    }
    fn notification(payload: &[u8]) -> StreamItem {
        use tsproto_packets::packets::{Direction, InHeader, PacketType};
        let mut header = [0; 11];
        header[10] = PacketType::Command as u8;
        StreamItem::MessageEvent(
            InMessage::new(&InHeader::new(Direction::S2C, &header), payload).unwrap(),
        )
    }

    #[tokio::test]
    async fn reconnect_discards_pending_mutation() {
        let (mut worker, _, reply) = active(Operation::CreateDirectory);
        worker.disconnected();
        worker.observe(StreamItem::MessageResult(MessageHandle(7), Ok(())));
        assert_eq!(
            reply.await.unwrap().err().as_deref(),
            Some("Connection interrupted")
        );
    }

    #[tokio::test]
    async fn suspended_download_can_be_cancelled() {
        let (mut worker, cancel, reply) =
            active(Operation::Download(DownloadTarget::fresh("unused".into())));
        worker.disconnected();
        assert!(worker.suspended.is_some());
        cancel.send_replace(true);
        worker.poll().await;
        assert!(worker.suspended.is_none());
        assert_eq!(reply.await.unwrap().err().unwrap(), "Cancelled");
    }

    #[tokio::test]
    async fn suspended_download_cannot_follow_a_different_server() {
        let (mut worker, _cancel, reply) =
            active(Operation::Download(DownloadTarget::fresh("unused".into())));
        worker.set_server_key("first");
        worker.disconnected();
        worker.set_server_key("second");
        assert!(worker.suspended.is_none());
        assert_eq!(
            reply.await.unwrap().err().unwrap(),
            "Server changed during file transfer"
        );
    }

    #[tokio::test]
    async fn new_job_resumes_only_a_matching_on_disk_prefix() {
        let temp =
            std::env::temp_dir().join(format!("opents-persistent-download-{}", std::process::id()));
        std::fs::create_dir(&temp).unwrap();
        let target = |name| DownloadTarget {
            path: temp.join(name),
            expected_size: Some(6),
            maximum_size: None,
        };
        let (_interrupt, interrupted) = watch::channel(false);
        let (_cancel, cancelled) = watch::channel(false);

        for (name, existing, size, expected) in [
            ("match", &b"abc"[..], 6, None),
            (
                "wrong-prefix",
                &b"acc"[..],
                6,
                Some("Remote file changed during download"),
            ),
            (
                "wrong-size",
                &b"abc"[..],
                7,
                Some("Remote file changed during download"),
            ),
            (
                "bad-length",
                &b"toolong"[..],
                6,
                Some("Local partial download changed"),
            ),
        ] {
            let target = target(name);
            let path = target.path.clone();
            std::fs::write(&path, existing).unwrap();
            let progress = Progress::default();
            let result = copy_download(
                target,
                &b"abcdef"[..],
                size,
                &progress,
                interrupted.clone(),
                cancelled.clone(),
            )
            .await;
            assert_eq!(
                result.as_ref().err().map(ToString::to_string).as_deref(),
                expected
            );
            if expected.is_none() {
                assert_eq!(std::fs::read(&path).unwrap(), b"abcdef");
                assert_eq!(progress.bytes.load(Ordering::Relaxed), 6);
            } else {
                assert_eq!(std::fs::read(&path).unwrap(), existing);
            }
        }

        let target = target("cancelled");
        std::fs::write(&target.path, b"abc").unwrap();
        let path = target.path.clone();
        let (_cancel, cancelled) = watch::channel(true);
        let result = copy_download(
            target,
            &b"abcdef"[..],
            6,
            &Progress::default(),
            interrupted,
            cancelled,
        )
        .await;
        assert_eq!(result.unwrap_err().to_string(), "Cancelled");
        assert_eq!(std::fs::read(&path).unwrap(), b"abc");
        std::fs::remove_dir_all(temp).unwrap();
    }

    #[tokio::test]
    async fn stale_job_cannot_submit_to_a_reconnected_session() {
        let (sender, mut requests) = mpsc::channel(1);
        let stale = job(3, String::new(), 4, sender);
        let reply =
            tokio::spawn(async move { stale.create_directory("/".into(), "stale".into()).await });
        let request = requests.recv().await.unwrap();
        let mut connection = Connection::build("127.0.0.1:1").connect().unwrap();
        let mut worker = Worker::default();
        worker.start(request, &mut connection, true, 5);
        assert_eq!(
            reply.await.unwrap().error.as_deref(),
            Some("Connection interrupted")
        );
        assert!(worker.active.is_none());
    }

    #[tokio::test]
    async fn replies_are_scoped_to_the_session_and_command() {
        let (mut previous, _, previous_rx) = active(Operation::CreateDirectory);
        let (mut current, _, mut current_rx) = active(Operation::Rename("new".into()));
        // Two live servers can have commands with the same handle.
        previous.observe(StreamItem::MessageResult(MessageHandle(7), Ok(())));
        assert!(previous_rx.await.unwrap().is_ok());

        current.observe(StreamItem::MessageResult(MessageHandle(6), Ok(())));
        current.observe(StreamItem::FiletransferFailed(
            tsclientlib::FiletransferHandle(42),
            tsclientlib::CommandError {
                error: tsclientlib::TsError::DatabaseEmptyResult,
                missing_permission: None,
            }
            .into(),
        ));
        assert!(matches!(
            current_rx.try_recv(),
            Err(oneshot::error::TryRecvError::Empty)
        ));
        current.observe(StreamItem::MessageResult(MessageHandle(7), Ok(())));
        assert!(current_rx.await.unwrap().unwrap().is_empty());
    }

    #[tokio::test]
    async fn directory_notifications_are_scoped_and_deduplicated() {
        let (mut worker, _cancel, rx) = active(Operation::List);
        for line in [
            &b"notifyfilelist cid=3 path=/ return_code=1:8 name=stale size=1 datetime=100 type=1"[..],
            b"notifyfilelist cid=3 path=/ return_code=1:7 name=one size=100 datetime=100 type=1",
            b"notifyfilelist cid=3 path=/ return_code=1:7 name=one size=120 datetime=101 type=1",
            b"notifyfilelist cid=3 path=/ return_code=1:7 name=sub size=0 datetime=100 type=0",
            b"notifyfilelistfinished cid=4 path=/",
            b"notifyfilelistfinished cid=3 path=/",
        ] {
            worker.observe(notification(line));
        }
        let rows = rx.await.unwrap().unwrap();
        assert_eq!(rows.len(), 2);
        assert_eq!((rows[0].name.as_str(), rows[0].size), ("one", 120));
        assert_eq!(rows[0].modified_at, 101);
        assert!(rows[1].directory);
    }

    #[tokio::test]
    async fn cancelled_list_drains_its_unkeyed_completion() {
        let (mut worker, cancel, rx) = active(Operation::List);
        cancel.send_replace(true);
        worker.poll().await;
        assert!(rx.await.unwrap().is_err());
        assert_eq!(worker.abandoned.len(), 1);
        worker.observe(notification(b"notifyfilelistfinished cid=3 path=/"));
        assert!(worker.abandoned.is_empty());
    }

    #[tokio::test(start_paused = true)]
    async fn reset_after_upload_needs_matching_server_confirmation() {
        let source = || std::fs::File::open("Cargo.toml").unwrap();
        let (mut worker, _cancel, mut done) = active(Operation::Upload(source(), 32, false));
        let confirmation = worker.active.as_ref().unwrap().upload_confirmed.subscribe();
        worker.active.as_mut().unwrap().copy =
            Some(tokio::spawn(confirm_upload(confirmation, async {
                Err(io::ErrorKind::ConnectionReset.into())
            })));
        tokio::task::yield_now().await;
        let status = |id| {
            StreamItem::FiletransferFailed(
                tsclientlib::FiletransferHandle(id),
                tsclientlib::CommandError {
                    error: tsclientlib::TsError::FileTransferComplete,
                    missing_permission: None,
                }
                .into(),
            )
        };
        worker.observe(status(41));
        assert!(done.try_recv().is_err());
        worker.observe(status(42));
        worker.poll().await;
        assert!(done.await.unwrap().is_ok());

        let (_tx, rx) = watch::channel(false);
        let failure = confirm_upload(rx, async { Err(io::ErrorKind::ConnectionReset.into()) })
            .await
            .unwrap_err();
        assert_eq!(failure.kind(), io::ErrorKind::ConnectionReset);
    }

    #[tokio::test]
    async fn early_server_completion_cannot_override_short_source() {
        let (mut worker, _cancel, done) = active(Operation::Upload(
            std::fs::File::open("Cargo.toml").unwrap(),
            32,
            false,
        ));
        worker.observe(StreamItem::FiletransferFailed(
            tsclientlib::FiletransferHandle(42),
            tsclientlib::CommandError {
                error: tsclientlib::TsError::FileTransferComplete,
                missing_permission: None,
            }
            .into(),
        ));
        assert!(*worker.active.as_ref().unwrap().upload_confirmed.borrow());
        worker.active.as_mut().unwrap().copy = Some(tokio::spawn(async {
            stream_exact(&b"short"[..], tokio::io::sink(), 32, &Progress::default()).await
        }));
        worker.poll().await;
        assert!(done.await.unwrap().is_err());
    }

    #[tokio::test]
    async fn negotiated_streams_round_trip_over_tcp() {
        use tokio::net::{TcpListener, TcpStream};
        use tsclientlib::{FileDownloadResult, FileUploadResult, FiletransferHandle};
        let bytes: Vec<_> = (0..200_000).map(|i| (i % 251) as u8).collect();
        let directory =
            std::env::temp_dir().join(format!("opents-file-roundtrip-{}", std::process::id()));
        std::fs::create_dir(&directory).unwrap();
        let source = directory.join("source");
        let destination = directory.join("destination");
        std::fs::write(&source, &bytes).unwrap();
        let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
        let addr = listener.local_addr().unwrap();
        let server = tokio::spawn(async move {
            // The size came from ftinitupload. The protocol does not require
            // the client to close its writing half to delimit the payload.
            let mut remote = vec![0; 200_000];
            let (mut socket, _) = listener.accept().await.unwrap();
            socket.read_exact(&mut remote).await.unwrap();
            drop(socket);
            let (mut socket, _) = listener.accept().await.unwrap();
            socket.write_all(&remote).await.unwrap();
            socket.shutdown().await.unwrap();
        });
        let size = bytes.len() as u64;
        let (mut upload, _u, done) = active(Operation::Upload(
            std::fs::File::open(source).unwrap(),
            size,
            false,
        ));
        upload.observe(StreamItem::FileUpload(
            FiletransferHandle(42),
            FileUploadResult {
                seek_position: 0,
                stream: TcpStream::connect(addr).await.unwrap(),
            },
        ));
        upload.poll().await;
        done.await.unwrap().unwrap();
        let (mut download, _d, done) = active(Operation::Download(DownloadTarget::fresh(
            destination.clone(),
        )));
        download.observe(StreamItem::FileDownload(
            FiletransferHandle(42),
            FileDownloadResult {
                size,
                stream: TcpStream::connect(addr).await.unwrap(),
            },
        ));
        download.poll().await;
        done.await.unwrap().unwrap();
        server.await.unwrap();
        assert_eq!(std::fs::read(destination).unwrap(), bytes);
        std::fs::remove_dir_all(directory).unwrap();
    }
}
