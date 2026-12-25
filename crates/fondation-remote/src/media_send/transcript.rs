//! Text of a sent audio or video file, only when the person asks. The dictation engines
//! (voice.rs) read it piece by piece, in the background; the result is kept on disk.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, LazyLock};

use axum::extract::{Path as AxumPath, Query, State};
use axum::http::{HeaderMap, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::{Json, extract::Query as AxumQuery};
use fondation_auth::write_atomic;
use parking_lot::Mutex;
use serde::{Deserialize, Serialize};
use serde_json::json;

use super::probe;
use crate::FondationRuntime;
use crate::voice::{TranscribeQuery, api_transcribe};

const RATE: usize = 16_000;
/// Length of a piece, and how far back its end may move to reach a silence.
const PIECE: usize = 60 * RATE;
const SEARCH: usize = 10 * RATE;
/// Longest file transcribed.
const MAX_MS: u64 = 60 * 60_000;
/// Under this peak a piece is silence: engines invent words on silence.
const SILENCE: u16 = 200;

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct Segment {
    pub start_ms: u64,
    pub end_ms: u64,
    pub text: String,
}

/// `none`, `working`, `ready` or `failed`, as the apps read it.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "state", rename_all = "snake_case")]
pub(crate) enum Transcript {
    None,
    Working {
        progress: f32,
    },
    Ready {
        engine: String,
        segments: Vec<Segment>,
    },
    Failed {
        error: String,
    },
}

/// Jobs of this run by (data folder, hash): the ones that work and the ones that failed.
type Jobs = HashMap<(PathBuf, String), Transcript>;
static JOBS: LazyLock<Mutex<Jobs>> = LazyLock::new(Default::default);

pub(super) fn file(data_dir: &Path, hash: &str) -> PathBuf {
    data_dir
        .join("media/transcripts")
        .join(format!("{hash}.json"))
}

fn current(data_dir: &Path, hash: &str) -> Transcript {
    if let Some(t) = JOBS.lock().get(&(data_dir.into(), hash.into())) {
        return t.clone();
    }
    std::fs::read(file(data_dir, hash))
        .ok()
        .and_then(|b| serde_json::from_slice(&b).ok())
        .unwrap_or(Transcript::None)
}

/// Where to cut `samples` into pieces of at most [`PIECE`]: at the quietest moment near the end
/// of each piece, so that no word is cut.
fn cuts(samples: &[i16]) -> Vec<(usize, usize)> {
    const WINDOW: usize = RATE / 5;
    let mut out = Vec::new();
    let mut from = 0;
    while samples.len() - from > PIECE {
        let end = from + PIECE;
        let quiet = (end - SEARCH..end - WINDOW)
            .step_by(WINDOW / 2)
            .min_by_key(|s| {
                let part = &samples[*s..*s + WINDOW];
                part.iter()
                    .map(|v| u64::from(v.unsigned_abs()))
                    .sum::<u64>()
            })
            .map_or(end, |s| s + WINDOW / 2);
        out.push((from, quiet));
        from = quiet;
    }
    if from < samples.len() {
        out.push((from, samples.len()));
    }
    out
}

/// A 16-bit mono WAV of `samples`.
fn wav(samples: &[i16]) -> Vec<u8> {
    let size = (samples.len() * 2) as u32;
    let mut b = Vec::with_capacity(44 + samples.len() * 2);
    b.extend(b"RIFF");
    b.extend((36 + size).to_le_bytes());
    b.extend(b"WAVEfmt ");
    b.extend(16u32.to_le_bytes());
    b.extend(1u16.to_le_bytes());
    b.extend(1u16.to_le_bytes());
    b.extend((RATE as u32).to_le_bytes());
    b.extend((RATE as u32 * 2).to_le_bytes());
    b.extend(2u16.to_le_bytes());
    b.extend(16u16.to_le_bytes());
    b.extend(b"data");
    b.extend(size.to_le_bytes());
    b.extend(samples.iter().flat_map(|s| s.to_le_bytes()));
    b
}

/// Reads every piece of `samples` with `engine`, in order.
async fn read_pieces<F, R>(
    samples: &[i16],
    mut engine: F,
    mut progress: impl FnMut(f32),
) -> Result<Vec<Segment>, String>
where
    F: FnMut(Vec<u8>) -> R,
    R: Future<Output = Result<String, String>>,
{
    let mut out = Vec::new();
    let ms = |n: usize| (n * 1000 / RATE) as u64;
    for (from, to) in cuts(samples) {
        let part = &samples[from..to];
        if part.iter().any(|s| s.unsigned_abs() > SILENCE) {
            let text = engine(wav(part)).await?.trim().to_string();
            if !text.is_empty() {
                out.push(Segment {
                    start_ms: ms(from),
                    end_ms: ms(to),
                    text,
                });
            }
        }
        progress(to as f32 / samples.len() as f32);
    }
    Ok(out)
}

async fn run(data_dir: &Path, blob: &Path, hash: &str, q: TranscribeQuery) -> Transcript {
    let failed = |error: &str| Transcript::Failed {
        error: error.into(),
    };
    let Ok(work) = tempfile::tempdir() else {
        return failed("The sound of this file could not be read.");
    };
    // The system tools read the format from the extension.
    let Some(named) = super::named_link(blob, work.path()) else {
        return failed("The sound of this file could not be read.");
    };
    if probe::audio_duration(&named)
        .await
        .is_some_and(|d| d > MAX_MS)
    {
        return failed("This file is longer than one hour.");
    }
    let out = work.path().join("speech.wav");
    if !probe::to_wav(&named, RATE as u32, &out).await {
        return failed("This file has no sound that can be read.");
    }
    let samples = probe::samples(&std::fs::read(&out).unwrap_or_default());
    let key = (data_dir.to_path_buf(), hash.to_string());
    let engine = q.engine.clone();
    let speak = |wav: Vec<u8>| {
        let q = q.clone();
        async move {
            api_transcribe(Query(q), HeaderMap::new(), wav.into())
                .await
                .map(|Json(v)| v["text"].as_str().unwrap_or_default().to_string())
                .map_err(|(_, Json(v))| v["error"].as_str().unwrap_or_default().to_string())
        }
    };
    let progress = |p: f32| {
        JOBS.lock()
            .insert(key.clone(), Transcript::Working { progress: p });
    };
    match read_pieces(&samples, speak, progress).await {
        Ok(segments) => Transcript::Ready { engine, segments },
        Err(e) => {
            tracing::warn!(engine = %engine, error = %e, "media_transcript_failed");
            failed("The speech engine could not read this file.")
        }
    }
}

pub(super) async fn api_get(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(hash): AxumPath<String>,
) -> Response {
    match super::stored(&rt, &hash) {
        Some(_) => Json(current(rt.store.data_dir(), &hash)).into_response(),
        None => super::missing(),
    }
}

/// Starts the transcript, or answers the one that exists. `engine`: `whisper`, `apple` or `cloud`
/// (with `provider`); by default the installed local model, else the Mac's. Never the cloud
/// unless asked: the file would leave the Mac.
pub(super) async fn api_start(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(hash): AxumPath<String>,
    AxumQuery(mut q): AxumQuery<TranscribeQuery>,
) -> Response {
    let Some((blob, kind)) = super::stored(&rt, &hash) else {
        return super::missing();
    };
    if kind.media_type == "image" {
        return (
            StatusCode::UNSUPPORTED_MEDIA_TYPE,
            Json(json!({ "error": "A picture has no sound.", "reason": "not-audio" })),
        )
            .into_response();
    }
    let data_dir = rt.store.data_dir().to_path_buf();
    let asked = !q.engine.is_empty();
    if q.engine.is_empty() {
        let local = crate::speech_models::active_model().is_some();
        q.engine = if local { "whisper" } else { "apple" }.into();
    }
    let key = (data_dir.clone(), hash.clone());
    let first = Transcript::Working { progress: 0.0 };
    {
        let now = current(&data_dir, &hash);
        let mut jobs = JOBS.lock();
        let working = matches!(jobs.get(&key), Some(Transcript::Working { .. }));
        if working || (!asked && matches!(now, Transcript::Ready { .. })) {
            return Json(now).into_response();
        }
        jobs.insert(key.clone(), first.clone());
    }
    tokio::spawn(async move {
        let done = run(&data_dir, &blob, &hash, q).await;
        let kept = matches!(done, Transcript::Ready { .. })
            && serde_json::to_vec(&done)
                .is_ok_and(|b| write_atomic(&file(&data_dir, &hash), &b).is_ok());
        let mut jobs = JOBS.lock();
        if kept {
            jobs.remove(&key);
        } else {
            jobs.insert(key, done);
        }
    });
    (StatusCode::ACCEPTED, Json(first)).into_response()
}

#[cfg(test)]
mod tests {
    use super::*;

    /// 150 s of tone, silent for a second at 55 s and at 112 s.
    fn speech() -> Vec<i16> {
        (0..150 * RATE)
            .map(|i| match i / RATE {
                55 | 112 => 0,
                _ => ((i % 100) as i16 - 50) * 100,
            })
            .collect()
    }

    #[test]
    fn pieces_end_on_a_silence_and_cover_everything() {
        let s = speech();
        let c = cuts(&s);
        assert_eq!(c.len(), 3);
        assert_eq!((c[0].0, c[2].1), (0, s.len()));
        assert!(c.windows(2).all(|w| w[0].1 == w[1].0));
        assert_eq!(c[0].1 / RATE, 55);
        assert_eq!(c[1].1 / RATE, 112);
        assert_eq!(cuts(&s[..RATE]), vec![(0, RATE)]);
        assert!(cuts(&[]).is_empty());
    }

    #[tokio::test]
    async fn segments_carry_their_time_and_silence_is_never_sent() {
        let mut s = speech();
        s.extend(vec![0i16; 120 * RATE]);
        let mut calls = 0;
        let mut seen = Vec::new();
        let engine = |wav: Vec<u8>| {
            calls += 1;
            assert!(wav.starts_with(b"RIFF"));
            assert!(probe::samples(&wav).len() <= PIECE);
            let n = calls;
            async move { Ok::<_, String>(format!(" part {n} ")) }
        };
        let out = read_pieces(&s, engine, |p| seen.push(p)).await.unwrap();
        assert_eq!(out[0].text, "part 1");
        assert_eq!(out[1].start_ms, out[0].end_ms);
        assert!(out.len() < cuts(&s).len(), "silent pieces are skipped");
        assert_eq!(seen.last(), Some(&1.0));

        let broken = |_: Vec<u8>| async { Err::<String, _>("no model".to_string()) };
        assert_eq!(
            read_pieces(&s, broken, |_| ()).await,
            Err("no model".into())
        );
    }
}
