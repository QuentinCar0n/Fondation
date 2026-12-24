//! Stored files, read progressively: `Range` (one range), `If-Range`, `If-None-Match`, `HEAD`.
//! A player starts before the end of the download, and a cut download resumes.

use std::io::SeekFrom;
use std::path::Path;

use axum::body::{Body, Bytes};
use axum::http::{HeaderMap, HeaderValue, StatusCode, header};
use axum::response::{IntoResponse, Response};
use tokio::io::{AsyncReadExt, AsyncSeekExt};

const CHUNK: usize = 256 * 1024;

/// What a `Range` header asks of a file of `len` bytes.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Part {
    Whole,
    /// First and last byte.
    Bytes(u64, u64),
    Unsatisfiable,
}

/// One `bytes=` range. A header this server does not serve (several ranges, another unit, a
/// malformed value) is ignored, as RFC 9110 allows: the whole file is the answer.
pub(crate) fn parse_range(value: Option<&str>, len: u64) -> Part {
    let Some(spec) = value.and_then(|v| v.trim().strip_prefix("bytes=")) else {
        return Part::Whole;
    };
    let Some((first, last)) = spec.split_once('-') else {
        return Part::Whole;
    };
    let digits = |s: &str| s.bytes().all(|b| b.is_ascii_digit());
    let (first, last) = (first.trim(), last.trim());
    if !digits(first) || !digits(last) || (first.is_empty() && last.is_empty()) {
        return Part::Whole;
    }
    // Digits only: a failed parse is a number past u64.
    let last_number = last.parse::<u64>().unwrap_or(u64::MAX);
    if first.is_empty() {
        return match last_number {
            0 => Part::Unsatisfiable,
            _ if len == 0 => Part::Unsatisfiable,
            n => Part::Bytes(len.saturating_sub(n), len - 1),
        };
    }
    let start = first.parse::<u64>().unwrap_or(u64::MAX);
    let end = if last.is_empty() {
        u64::MAX
    } else {
        last_number
    };
    if end < start {
        return Part::Whole;
    }
    if start >= len {
        return Part::Unsatisfiable;
    }
    Part::Bytes(start, end.min(len - 1))
}

/// Serves the blob at `path`. Content addressed: the hash is the entity tag and never changes.
pub(crate) async fn blob(path: &Path, hash: &str, mime: &str, headers: &HeaderMap) -> Response {
    let Ok(mut file) = tokio::fs::File::open(path).await else {
        return (StatusCode::NOT_FOUND, "asset not found").into_response();
    };
    let Ok(len) = file.metadata().await.map(|m| m.len()) else {
        return StatusCode::INTERNAL_SERVER_ERROR.into_response();
    };
    let etag = format!("\"{hash}\"");
    let text = |name| {
        headers
            .get(name)
            .and_then(|v: &HeaderValue| v.to_str().ok())
    };
    let mut out = HeaderMap::new();
    let mut set = |name, value: &str| {
        if let Ok(v) = HeaderValue::from_str(value) {
            out.insert(name, v);
        }
    };
    set(header::CONTENT_TYPE, mime);
    set(header::ETAG, &etag);
    set(header::ACCEPT_RANGES, "bytes");
    set(header::X_CONTENT_TYPE_OPTIONS, "nosniff");
    set(
        header::CACHE_CONTROL,
        "private, max-age=31536000, immutable",
    );
    if text(header::IF_NONE_MATCH).is_some_and(|v| v.split(',').any(|t| t.trim() == etag)) {
        return (StatusCode::NOT_MODIFIED, out).into_response();
    }
    let same = text(header::IF_RANGE).is_none_or(|v| v.trim() == etag);
    let range = text(header::RANGE).filter(|_| same);
    let (status, start, size) = match parse_range(range, len) {
        Part::Whole => (StatusCode::OK, 0, len),
        Part::Bytes(a, b) => {
            set(header::CONTENT_RANGE, &format!("bytes {a}-{b}/{len}"));
            (StatusCode::PARTIAL_CONTENT, a, b - a + 1)
        }
        Part::Unsatisfiable => {
            set(header::CONTENT_RANGE, &format!("bytes */{len}"));
            return (StatusCode::RANGE_NOT_SATISFIABLE, out).into_response();
        }
    };
    set(header::CONTENT_LENGTH, &size.to_string());
    if start > 0 && file.seek(SeekFrom::Start(start)).await.is_err() {
        return StatusCode::INTERNAL_SERVER_ERROR.into_response();
    }
    let stream = futures_util::stream::try_unfold(file.take(size), |mut f| async move {
        let mut buf = Vec::with_capacity(CHUNK.min(f.limit() as usize));
        let n = f.read_buf(&mut buf).await?;
        Ok::<_, std::io::Error>((n > 0).then(|| (Bytes::from(buf), f)))
    });
    (status, out, Body::from_stream(stream)).into_response()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ranges() {
        for (value, want) in [
            (None, Part::Whole),
            (Some("bytes=0-1"), Part::Bytes(0, 1)),
            (Some("bytes=4-"), Part::Bytes(4, 9)),
            (Some("bytes=4-400"), Part::Bytes(4, 9)),
            (Some("bytes=-3"), Part::Bytes(7, 9)),
            (Some("bytes=-30"), Part::Bytes(0, 9)),
            (Some("bytes=10-"), Part::Unsatisfiable),
            (Some("bytes=-0"), Part::Unsatisfiable),
            (Some("bytes=99999999999999999999-"), Part::Unsatisfiable),
            (Some("bytes=5-2"), Part::Whole),
            (Some("bytes=0-1,4-5"), Part::Whole),
            (Some("items=0-1"), Part::Whole),
            (Some("bytes=-"), Part::Whole),
            (Some("bytes=a-b"), Part::Whole),
        ] {
            assert_eq!(parse_range(value, 10), want, "{value:?}");
        }
        assert_eq!(parse_range(Some("bytes=0-"), 0), Part::Unsatisfiable);
        assert_eq!(parse_range(Some("bytes=-1"), 0), Part::Unsatisfiable);
    }
}
