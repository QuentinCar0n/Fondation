//! The byte variant of the generic call: images, downloads, attachments and other uploads.
//!
//! A small answer comes back as bytes; a larger one goes to a new file in a folder the app gives.
//! A file to send is streamed from its path, never read whole. A transfer has no total time
//! limit, only a limit on silence (no byte sent or received), can report its progress, and can
//! be cancelled: a cancelled or failed download leaves no file behind.

use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use reqwest::header::HeaderMap;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::time::Instant;
use tokio_util::sync::CancellationToken;

use crate::client::{FondationClient, lock};
use crate::error::{ClientError, error_from_bytes};
use crate::request::{
    HttpHeader, QueryItem, RequestMethod, accepted, answer_headers, build_url, check_json,
    check_path, request_headers,
};
use crate::transport::{net, read_capped};

/// Default limit on silence.
const DEFAULT_IDLE: Duration = Duration::from_secs(60);
/// Default size above which an answer goes to a file.
const DEFAULT_IN_MEMORY: u64 = 4 << 20;
/// Largest answer kept in memory, whatever the app asks.
const MAX_IN_MEMORY: u64 = 64 << 20;
/// Replaces the client's own total limit: silence is what ends a transfer.
const NO_TOTAL_LIMIT: Duration = Duration::from_secs(7 * 24 * 3600);
const CHUNK: usize = 64 * 1024;
/// Bytes gathered before a write to the disk.
const FILE_BUFFER: usize = 1 << 20;
const REPORT_EVERY: Duration = Duration::from_millis(50);
const MAX_ERROR_BODY: usize = 256 * 1024;

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum TransferPhase {
    Sending,
    Receiving,
}

/// Follows a transfer. Called on a thread of the core, one call at a time, at most every 50 ms;
/// steps are skipped while a call runs, and the last one of a transfer that succeeds always
/// comes before the call returns.
#[uniffi::export(with_foreign)]
pub trait TransferObserver: Send + Sync {
    /// `total` is `None` when the daemon does not say how much comes.
    fn on_progress(&self, phase: TransferPhase, done: u64, total: Option<u64>);
}

/// Progress and cancellation of one transfer. Use a new one for each call.
#[derive(uniffi::Object)]
pub struct Transfer {
    observer: Option<Arc<dyn TransferObserver>>,
    cancel: CancellationToken,
}

#[uniffi::export]
impl Transfer {
    #[uniffi::constructor]
    pub fn new(observer: Option<Arc<dyn TransferObserver>>) -> Arc<Self> {
        Arc::new(Self {
            observer,
            cancel: CancellationToken::new(),
        })
    }

    /// Ends the call that carries this transfer with `ClientError::Cancelled`, now or as soon as
    /// it starts. After the call returned: nothing.
    pub fn cancel(&self) {
        self.cancel.cancel();
    }
}

/// One file of a form, named `name`, streamed from `path`.
#[derive(Debug, Clone, uniffi::Record)]
pub struct FilePart {
    pub name: String,
    pub file_name: String,
    pub content_type: String,
    pub path: String,
}

#[derive(Debug, Clone, uniffi::Enum)]
pub enum RequestBody {
    Json {
        json: String,
    },
    Bytes {
        content_type: String,
        data: Vec<u8>,
    },
    /// Streamed from the disk.
    File {
        content_type: String,
        path: String,
    },
    /// `multipart/form-data`. An empty list is an empty form.
    Form {
        parts: Vec<FilePart>,
    },
}

#[derive(Debug, Clone, Default, uniffi::Record)]
pub struct BytesOptions {
    /// Longest time without a byte sent or received (a route that thinks before it answers counts
    /// as silence). Left out: 60 s.
    #[uniffi(default = None)]
    pub idle_timeout_ms: Option<u64>,
    /// See `RequestOptions::headers`.
    #[uniffi(default = None)]
    pub headers: Option<Vec<HttpHeader>>,
    /// See `RequestOptions::any_status`.
    #[uniffi(default = false)]
    pub any_status: bool,
    /// Folder for an answer larger than `max_in_memory`, made when missing. Without one, such
    /// an answer is refused.
    #[uniffi(default = None)]
    pub folder: Option<String>,
    /// Largest answer returned as bytes. Left out: 4 MiB. 0: always a file.
    #[uniffi(default = None)]
    pub max_in_memory: Option<u64>,
}

/// The answer of a byte call, in `data` or in the file `file_path`, never both.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BytesResponse {
    pub status: u16,
    /// See `JsonResponse::headers`. The name the daemon suggests is in `content-disposition`: it
    /// comes from outside, so an app must not use it as a path.
    pub headers: Vec<HttpHeader>,
    pub size: u64,
    pub data: Option<Vec<u8>>,
    /// A new file with a generated name, which is the app's to move or delete.
    pub file_path: Option<String>,
}

struct Step {
    phase: TransferPhase,
    done: u64,
    total: Option<u64>,
    /// Last byte sent or received.
    moved_at: Instant,
    reported_at: Option<Instant>,
}

/// Counts the bytes of one call, for the silence limit and for the observer.
struct Progress {
    observer: Option<Arc<dyn TransferObserver>>,
    step: Mutex<Step>,
    /// One report at a time.
    turn: Arc<tokio::sync::Semaphore>,
}

impl Progress {
    fn new(observer: Option<Arc<dyn TransferObserver>>) -> Arc<Self> {
        Arc::new(Self {
            observer,
            step: Mutex::new(Step {
                phase: TransferPhase::Sending,
                done: 0,
                total: None,
                moved_at: Instant::now(),
                reported_at: None,
            }),
            turn: Arc::new(tokio::sync::Semaphore::new(1)),
        })
    }

    fn begin(&self, phase: TransferPhase, total: Option<u64>) {
        *lock(&self.step) = Step {
            phase,
            done: 0,
            total,
            moved_at: Instant::now(),
            reported_at: None,
        };
    }

    fn moved(&self, n: usize) {
        let mut s = lock(&self.step);
        s.done += n as u64;
        s.moved_at = Instant::now();
        let Some(observer) = &self.observer else {
            return;
        };
        if s.reported_at.is_some_and(|at| at.elapsed() < REPORT_EVERY) {
            return;
        }
        if let Ok(turn) = Arc::clone(&self.turn).try_acquire_owned() {
            s.reported_at = Some(Instant::now());
            let (observer, phase, done, total) = (Arc::clone(observer), s.phase, s.done, s.total);
            tokio::task::spawn_blocking(move || {
                report(observer.as_ref(), phase, done, total);
                drop(turn);
            });
        }
    }

    /// The last step of a phase, after the reports under way.
    async fn settle(&self) {
        let Some(observer) = self.observer.clone() else {
            return;
        };
        let Ok(turn) = Arc::clone(&self.turn).acquire_owned().await else {
            return;
        };
        let (phase, done, total) = {
            let s = lock(&self.step);
            (s.phase, s.done, s.total)
        };
        let _ = tokio::task::spawn_blocking(move || {
            report(observer.as_ref(), phase, done, total);
            drop(turn);
        })
        .await;
    }

    /// Runs `fut` until no byte moved for `idle`.
    async fn until_silent<T>(
        &self,
        idle: Duration,
        fut: impl std::future::Future<Output = Result<T, ClientError>>,
    ) -> Result<T, ClientError> {
        tokio::pin!(fut);
        loop {
            let deadline = lock(&self.step).moved_at + idle;
            tokio::select! {
                r = &mut fut => return r,
                _ = tokio::time::sleep_until(deadline) => {
                    if lock(&self.step).moved_at + idle <= Instant::now() {
                        return Err(ClientError::network("the transfer stalled"));
                    }
                }
            }
        }
    }
}

fn report(observer: &dyn TransferObserver, phase: TransferPhase, done: u64, total: Option<u64>) {
    let call = std::panic::AssertUnwindSafe(|| observer.on_progress(phase, done, total));
    if std::panic::catch_unwind(call).is_err() {
        tracing::error!("transfer callback panicked");
    }
}

fn unreadable(e: &std::io::Error) -> ClientError {
    ClientError::invalid_state(&format!("the file to send cannot be read: {}", e.kind()))
}

fn unwritable(e: &std::io::Error) -> ClientError {
    ClientError::invalid_state(&format!("the answer cannot be written: {}", e.kind()))
}

/// Opens a file to send: its size and a body that streams exactly that many bytes.
fn file_body(path: &str, progress: &Arc<Progress>) -> Result<(u64, reqwest::Body), ClientError> {
    let file = std::fs::File::open(path).map_err(|e| unreadable(&e))?;
    let meta = file.metadata().map_err(|e| unreadable(&e))?;
    if !meta.is_file() {
        return Err(ClientError::invalid_state("the path to send is not a file"));
    }
    let len = meta.len();
    let reader = tokio::fs::File::from_std(file).take(len);
    let progress = Arc::clone(progress);
    let chunks = futures_util::stream::try_unfold(reader, move |mut reader| {
        let progress = Arc::clone(&progress);
        async move {
            let mut buf = vec![0u8; CHUNK];
            let n = reader.read(&mut buf).await?;
            if n == 0 {
                return Ok::<_, std::io::Error>(None);
            }
            buf.truncate(n);
            progress.moved(n);
            Ok(Some((buf, reader)))
        }
    });
    Ok((len, reqwest::Body::wrap_stream(chunks)))
}

/// A download in progress: removed when dropped before `keep`.
struct PartFile {
    path: PathBuf,
    file: Option<tokio::io::BufWriter<tokio::fs::File>>,
}

impl PartFile {
    async fn create(folder: &Path) -> Result<Self, ClientError> {
        let make = async {
            tokio::fs::create_dir_all(folder).await?;
            let path = folder.join(format!("fondation-{}.part", uuid::Uuid::new_v4()));
            let file = tokio::fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .open(&path)
                .await?;
            Ok::<_, std::io::Error>(Self {
                path,
                file: Some(tokio::io::BufWriter::with_capacity(FILE_BUFFER, file)),
            })
        };
        make.await.map_err(|e| unwritable(&e))
    }

    async fn write(&mut self, bytes: &[u8]) -> Result<(), ClientError> {
        match &mut self.file {
            Some(f) => f.write_all(bytes).await.map_err(|e| unwritable(&e)),
            None => Err(ClientError::invalid_state("the file is closed")),
        }
    }

    /// Ends the file and gives it its final name.
    async fn keep(mut self) -> Result<String, ClientError> {
        let done = self.path.with_extension("");
        if let Some(mut f) = self.file.take() {
            f.flush().await.map_err(|e| unwritable(&e))?;
            // Closed before the rename: Windows refuses to rename an open file.
            drop(f.into_inner().into_std().await);
        }
        tokio::fs::rename(&self.path, &done)
            .await
            .map_err(|e| unwritable(&e))?;
        Ok(done.to_string_lossy().into_owned())
    }
}

impl Drop for PartFile {
    fn drop(&mut self) {
        // Closed first (Windows). After `keep` the name is gone and this does nothing.
        if let Some(f) = self.file.take()
            && let Ok(f) = f.into_inner().try_into_std()
        {
            drop(f);
        }
        let _ = std::fs::remove_file(&self.path);
    }
}

/// A checked byte call, ready to be sent (again after a refused credential).
pub(crate) struct ByteCall {
    method: RequestMethod,
    path: String,
    query: Vec<QueryItem>,
    body: Option<RequestBody>,
    headers: HeaderMap,
    any_status: bool,
    idle: Duration,
    folder: Option<PathBuf>,
    max_in_memory: u64,
    progress: Arc<Progress>,
    cancel: CancellationToken,
}

impl ByteCall {
    pub fn new(
        method: RequestMethod,
        path: String,
        query: Vec<QueryItem>,
        body: Option<RequestBody>,
        options: BytesOptions,
        transfer: Option<Arc<Transfer>>,
    ) -> Result<Self, ClientError> {
        check_path(&path)?;
        if let Some(RequestBody::Json { json }) = &body {
            check_json(json)?;
        }
        Ok(Self {
            method,
            path,
            query,
            body,
            headers: request_headers(options.headers.as_deref())?,
            any_status: options.any_status,
            idle: options
                .idle_timeout_ms
                .filter(|ms| *ms > 0)
                .map_or(DEFAULT_IDLE, Duration::from_millis)
                .min(NO_TOTAL_LIMIT),
            folder: options.folder.filter(|f| !f.is_empty()).map(PathBuf::from),
            max_in_memory: options
                .max_in_memory
                .unwrap_or(DEFAULT_IN_MEMORY)
                .min(MAX_IN_MEMORY),
            progress: Progress::new(transfer.as_ref().and_then(|t| t.observer.clone())),
            cancel: transfer.map_or_else(CancellationToken::new, |t| t.cancel.clone()),
        })
    }

    pub fn build(
        &self,
        http: &reqwest::Client,
        base: &str,
    ) -> Result<reqwest::RequestBuilder, ClientError> {
        use reqwest::header::{CONTENT_LENGTH, CONTENT_TYPE};
        let mut req = http
            .request(
                self.method.wire(),
                build_url(base, &self.path, &self.query)?,
            )
            .headers(self.headers.clone())
            .timeout(NO_TOTAL_LIMIT);
        let mut total = 0;
        match &self.body {
            None => {}
            Some(RequestBody::Json { json }) => {
                req = req
                    .header(CONTENT_TYPE, "application/json")
                    .body(json.clone());
            }
            Some(RequestBody::Bytes { content_type, data }) => {
                req = req.header(CONTENT_TYPE, content_type).body(data.clone());
            }
            Some(RequestBody::File { content_type, path }) => {
                let (len, body) = file_body(path, &self.progress)?;
                total = len;
                req = req
                    .header(CONTENT_TYPE, content_type)
                    .header(CONTENT_LENGTH, len)
                    .body(body);
            }
            Some(RequestBody::Form { parts }) => {
                let mut form = reqwest::multipart::Form::new();
                for p in parts {
                    let (len, body) = file_body(&p.path, &self.progress)?;
                    total += len;
                    let part = reqwest::multipart::Part::stream_with_length(body, len)
                        .file_name(p.file_name.clone())
                        .mime_str(&p.content_type)
                        .map_err(|_| ClientError::bad_argument("invalid content type"))?;
                    form = form.part(p.name.clone(), part);
                }
                req = req.multipart(form);
            }
        }
        self.progress.begin(TransferPhase::Sending, Some(total));
        Ok(req)
    }

    fn sends_files(&self) -> bool {
        matches!(
            self.body,
            Some(RequestBody::File { .. } | RequestBody::Form { .. })
        )
    }

    /// Runs the call: `send` sends what `build` makes and gives the answer back.
    pub async fn run(
        &self,
        send: impl std::future::Future<Output = Result<reqwest::Response, ClientError>>,
        refusal: fn(u16, &[u8]) -> ClientError,
    ) -> Result<BytesResponse, ClientError> {
        let work = async {
            let resp = self.progress.until_silent(self.idle, send).await?;
            if self.sends_files() {
                self.progress.settle().await;
            }
            self.receive(resp, refusal).await
        };
        tokio::select! {
            biased;
            _ = self.cancel.cancelled() => Err(ClientError::Cancelled),
            r = work => r,
        }
    }

    async fn receive(
        &self,
        mut resp: reqwest::Response,
        refusal: fn(u16, &[u8]) -> ClientError,
    ) -> Result<BytesResponse, ClientError> {
        let status = resp.status().as_u16();
        let headers = answer_headers(resp.headers());
        let announced = resp.content_length();
        self.progress.begin(TransferPhase::Receiving, announced);
        if !accepted(status, self.any_status) {
            let body = self
                .progress
                .until_silent(self.idle, read_capped(resp, MAX_ERROR_BODY))
                .await
                .unwrap_or_default();
            return Err(refusal(status, &body));
        }
        let mut memory = Vec::new();
        let mut file: Option<PartFile> = None;
        let mut size = 0u64;
        // A file from the start when it is known to be one.
        if self.max_in_memory == 0 || announced.is_some_and(|n| n > self.max_in_memory) {
            file = Some(self.part_file().await?);
        }
        loop {
            let next = async { resp.chunk().await.map_err(net) };
            let Some(chunk) = self.progress.until_silent(self.idle, next).await? else {
                break;
            };
            size += chunk.len() as u64;
            if file.is_none() && size > self.max_in_memory {
                let mut f = self.part_file().await?;
                f.write(&std::mem::take(&mut memory)).await?;
                file = Some(f);
            }
            match &mut file {
                Some(f) => f.write(&chunk).await?,
                None => memory.extend_from_slice(&chunk),
            }
            self.progress.moved(chunk.len());
        }
        // A cancel ends here at the latest: past it, the file stays.
        self.progress.settle().await;
        let file_path = match file {
            Some(f) => Some(f.keep().await?),
            None => None,
        };
        Ok(BytesResponse {
            status,
            headers,
            size,
            data: file_path.is_none().then_some(memory),
            file_path,
        })
    }

    async fn part_file(&self) -> Result<PartFile, ClientError> {
        match &self.folder {
            Some(folder) => PartFile::create(folder).await,
            None => Err(ClientError::bad_argument(
                "the answer is larger than max_in_memory and no folder was given",
            )),
        }
    }
}

#[uniffi::export]
impl FondationClient {
    /// The byte variant of `request`: same routes, transports and errors. For images, downloads
    /// (`folder`) and uploads (`RequestBody::File`). `transfer` reports progress and cancels.
    pub async fn request_bytes(
        &self,
        method: RequestMethod,
        path: String,
        query: Vec<QueryItem>,
        body: Option<RequestBody>,
        options: BytesOptions,
        transfer: Option<Arc<Transfer>>,
    ) -> Result<BytesResponse, ClientError> {
        let call = ByteCall::new(method, path, query, body, options, transfer)?;
        let transport = self.attached()?;
        let t = Arc::clone(&transport);
        self.authed_on(&transport, async move {
            call.run(
                t.execute(|http, base| call.build(http, base)),
                error_from_bytes,
            )
            .await
        })
        .await
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test(start_paused = true)]
    async fn silence_ends_a_transfer_and_movement_does_not() {
        let p = Progress::new(None);
        let idle = Duration::from_secs(10);
        let stuck = p
            .until_silent(idle, std::future::pending::<Result<(), _>>())
            .await;
        assert!(matches!(stuck, Err(ClientError::Network { .. })));
        p.begin(TransferPhase::Receiving, None);
        let slow = async {
            for _ in 0..10 {
                tokio::time::sleep(Duration::from_secs(9)).await;
                p.moved(1);
            }
            Ok(())
        };
        assert!(p.until_silent(idle, slow).await.is_ok());
    }

    #[tokio::test]
    async fn a_part_file_is_removed_unless_kept() {
        let d = tempfile::tempdir().unwrap();
        let folder = d.path().join("made");
        let mut f = PartFile::create(&folder).await.unwrap();
        f.write(b"abc").await.unwrap();
        drop(f);
        assert_eq!(std::fs::read_dir(&folder).unwrap().count(), 0);
        let mut f = PartFile::create(&folder).await.unwrap();
        f.write(b"abc").await.unwrap();
        let path = f.keep().await.unwrap();
        assert_eq!(std::fs::read(&path).unwrap(), b"abc");
        assert!(!path.ends_with(".part"));
        assert_eq!(std::fs::read_dir(&folder).unwrap().count(), 1);
    }
}
