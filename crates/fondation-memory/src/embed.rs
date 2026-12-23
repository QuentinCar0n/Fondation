//! Local embeddings: `intfloat/multilingual-e5-small` (int8 ONNX, 384 dimensions, French and
//! English), downloaded on first use into `<data dir>/models/multilingual-e5-small/`.
//!
//! The daemon downloads the files (it owns the HTTP client) and reports progress here; this
//! module checks their SHA-256, loads the model and embeds texts. Until the state is
//! [`EmbedPhase::Ready`], callers fall back to keyword recall and never wait.

use std::path::{Path, PathBuf};

use parking_lot::Mutex;
use serde::Serialize;
use sha2::{Digest, Sha256};

/// Pinned revision of the model repository, so a file never changes under its checksum.
pub const MODEL_REVISION: &str = "614241f622f53c4eeff9890bdc4f31cfecc418b3";
pub const MODEL_DIR_NAME: &str = "multilingual-e5-small";

/// One file of the model: name on disk, path in the repository, SHA-256 when it is large.
pub struct ModelFile {
    pub name: &'static str,
    pub remote: &'static str,
    pub sha256: Option<&'static str>,
    pub size: u64,
}

pub const MODEL_FILES: &[ModelFile] = &[
    ModelFile {
        name: "model.onnx",
        remote: "onnx/model_qint8_avx512_vnni.onnx",
        sha256: Some("dd476dd0c2514e9b9be83aeb3853fac0763e0bdf4a71645407587d77c48a2d88"),
        size: 118_346_824,
    },
    ModelFile {
        name: "tokenizer.json",
        remote: "onnx/tokenizer.json",
        sha256: Some("0b44a9d7b51c3c62626640cda0e2c2f70fdacdc25bbbd68038369d14ebdf4c39"),
        size: 17_082_730,
    },
    ModelFile {
        name: "config.json",
        remote: "onnx/config.json",
        sha256: None,
        size: 653,
    },
    ModelFile {
        name: "special_tokens_map.json",
        remote: "onnx/special_tokens_map.json",
        sha256: None,
        size: 167,
    },
    ModelFile {
        name: "tokenizer_config.json",
        remote: "onnx/tokenizer_config.json",
        sha256: None,
        size: 443,
    },
];

/// Download URL of a model file at the pinned revision.
pub fn file_url(f: &ModelFile) -> String {
    format!(
        "https://huggingface.co/intfloat/multilingual-e5-small/resolve/{MODEL_REVISION}/{}",
        f.remote
    )
}

/// Total download size, in bytes (about 135 MB).
pub fn total_bytes() -> u64 {
    MODEL_FILES.iter().map(|f| f.size).sum()
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase", tag = "state")]
pub enum EmbedPhase {
    /// Not downloaded yet: keyword recall only.
    Missing,
    Downloading {
        done: u64,
        total: u64,
    },
    /// Files present, model not loaded yet (loads on the next embed).
    Downloaded,
    Ready,
    Failed {
        error: String,
    },
    /// Built without local embeddings (no `embeddings` feature, an Intel Mac, or Windows).
    Unavailable,
}

/// This build embeds texts locally. False without the `embeddings` feature, on Intel Macs,
/// where ort-sys has no prebuilt ONNX Runtime, and on Windows, where the prebuilt one does not
/// link with the static C runtime of the release: recall is keyword only there.
pub const EMBEDDINGS_BUILT: bool = cfg!(all(
    feature = "embeddings",
    not(any(
        windows,
        all(target_os = "macos", target_arch = "x86_64")
    ))
));

pub struct Embedder {
    dir: PathBuf,
    phase: Mutex<EmbedPhase>,
    #[cfg(all(
        feature = "embeddings",
        not(any(windows, all(target_os = "macos", target_arch = "x86_64")))
    ))]
    model: Mutex<Option<fastembed::TextEmbedding>>,
}

/// The file is there with the expected size and checksum.
pub fn file_ok(dir: &Path, f: &ModelFile) -> bool {
    let p = dir.join(f.name);
    let Ok(meta) = std::fs::metadata(&p) else {
        return false;
    };
    if f.sha256.is_none() {
        return meta.len() > 0;
    }
    meta.len() == f.size
}

/// SHA-256 of a downloaded file matches.
pub fn checksum_ok(path: &Path, f: &ModelFile) -> bool {
    let Some(want) = f.sha256 else {
        return true;
    };
    let Ok(mut file) = std::fs::File::open(path) else {
        return false;
    };
    let mut h = Sha256::new();
    if std::io::copy(&mut file, &mut h).is_err() {
        return false;
    }
    let got = h.finalize();
    let hex: String = got.iter().map(|b| format!("{b:02x}")).collect();
    hex == want
}

impl Embedder {
    pub fn new(models_dir: &Path) -> Self {
        let dir = models_dir.join(MODEL_DIR_NAME);
        let phase = if !EMBEDDINGS_BUILT {
            EmbedPhase::Unavailable
        } else if MODEL_FILES.iter().all(|f| file_ok(&dir, f)) {
            EmbedPhase::Downloaded
        } else {
            EmbedPhase::Missing
        };
        Self {
            dir,
            phase: Mutex::new(phase),
            #[cfg(all(
                feature = "embeddings",
                not(any(windows, all(target_os = "macos", target_arch = "x86_64")))
            ))]
            model: Mutex::new(None),
        }
    }

    pub fn dir(&self) -> &Path {
        &self.dir
    }

    pub fn phase(&self) -> EmbedPhase {
        self.phase.lock().clone()
    }

    pub fn set_phase(&self, p: EmbedPhase) {
        *self.phase.lock() = p;
    }

    /// The model is downloaded (loaded or about to be).
    pub fn available(&self) -> bool {
        matches!(
            *self.phase.lock(),
            EmbedPhase::Ready | EmbedPhase::Downloaded
        )
    }

    /// Embeds stored texts (`passage:` prefix). `None` while the model is not available.
    pub fn passages(&self, texts: &[&str]) -> Option<Vec<Vec<f32>>> {
        let input: Vec<String> = texts.iter().map(|t| format!("passage: {t}")).collect();
        self.run(input)
    }

    /// Embeds a search query (`query:` prefix).
    pub fn query(&self, text: &str) -> Option<Vec<f32>> {
        self.run(vec![format!("query: {text}")])?.into_iter().next()
    }

    #[cfg(all(
        feature = "embeddings",
        not(any(windows, all(target_os = "macos", target_arch = "x86_64")))
    ))]
    fn run(&self, input: Vec<String>) -> Option<Vec<Vec<f32>>> {
        if !self.available() || input.is_empty() {
            return None;
        }
        let mut guard = self.model.lock();
        if guard.is_none() {
            match self.load() {
                Ok(m) => {
                    *guard = Some(m);
                    self.set_phase(EmbedPhase::Ready);
                }
                Err(e) => {
                    tracing::warn!(error = %e, "memory_embeddings_load_failed");
                    self.set_phase(EmbedPhase::Failed { error: e });
                    return None;
                }
            }
        }
        let model = guard.as_mut()?;
        match model.embed(input, Some(16)) {
            Ok(v) => Some(v),
            Err(e) => {
                tracing::warn!(error = %e, "memory_embed_failed");
                None
            }
        }
    }

    #[cfg(not(all(
        feature = "embeddings",
        not(any(windows, all(target_os = "macos", target_arch = "x86_64")))
    )))]
    fn run(&self, _input: Vec<String>) -> Option<Vec<Vec<f32>>> {
        None
    }

    #[cfg(all(
        feature = "embeddings",
        not(any(windows, all(target_os = "macos", target_arch = "x86_64")))
    ))]
    fn load(&self) -> Result<fastembed::TextEmbedding, String> {
        use fastembed::{
            AutoDevicePolicy, InitOptionsUserDefined, Pooling, TextEmbedding, TokenizerFiles,
            UserDefinedEmbeddingModel,
        };
        let rd = |n: &str| std::fs::read(self.dir.join(n)).map_err(|e| format!("{n}: {e}"));
        let model = UserDefinedEmbeddingModel::new(
            rd("model.onnx")?,
            TokenizerFiles {
                tokenizer_file: rd("tokenizer.json")?,
                config_file: rd("config.json")?,
                special_tokens_map_file: rd("special_tokens_map.json")?,
                tokenizer_config_file: rd("tokenizer_config.json")?,
            },
        )
        .with_pooling(Pooling::Mean);
        // CPU only (CoreML compiles the model into a temporary folder and gains nothing at
        // this size); two threads so a backfill never takes the whole machine.
        let opts = InitOptionsUserDefined::default()
            .with_auto_device(AutoDevicePolicy::PreferCPU)
            .with_intra_threads(2)
            .with_max_length(256);
        TextEmbedding::try_new_from_user_defined(model, opts).map_err(|e| e.to_string())
    }
}

/// Cosine similarity of two vectors.
pub fn cosine(a: &[f32], b: &[f32]) -> f32 {
    let (mut dot, mut na, mut nb) = (0.0f32, 0.0f32, 0.0f32);
    for (x, y) in a.iter().zip(b) {
        dot += x * y;
        na += x * x;
        nb += y * y;
    }
    if na == 0.0 || nb == 0.0 {
        return 0.0;
    }
    dot / (na.sqrt() * nb.sqrt())
}
