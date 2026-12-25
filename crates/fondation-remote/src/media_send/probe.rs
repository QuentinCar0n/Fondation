//! What a file is, read from its bytes and never from its name, and what the apps need before
//! it loads: size, duration, a poster, a waveform.

use std::io::{Read, Seek, SeekFrom};
use std::path::Path;
use std::process::Stdio;
use std::time::Duration;

use tokio::process::Command;

/// Peaks in a waveform.
const PEAKS: usize = 48;
/// Longest audio a waveform is made for: past it, reading the file is no longer cheap.
const WAVEFORM_MAX_MS: u64 = 20 * 60_000;
const TOOL_TIMEOUT: Duration = Duration::from_secs(20);
const POSTER_PX: &str = "1024";
/// Largest `moov` box read in memory.
const MOOV_MAX: u64 = 64 << 20;

/// Type of a file: `image`, `video` or `audio`, its MIME type and its usual extension.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Kind {
    pub media_type: &'static str,
    pub mime: &'static str,
    pub ext: &'static str,
}

const fn kind(media_type: &'static str, mime: &'static str, ext: &'static str) -> Kind {
    Kind {
        media_type,
        mime,
        ext,
    }
}

const MP4: Kind = kind("video", "video/mp4", "mp4");
const M4A: Kind = kind("audio", "audio/mp4", "m4a");

/// Type from the first bytes. The error is a sentence for the agent.
pub(crate) fn sniff(head: &[u8]) -> Result<Kind, &'static str> {
    let at = |n: usize, m: &[u8]| head.get(n..n + m.len()) == Some(m);
    if at(4, b"ftyp") {
        return Ok(match head.get(8..12).unwrap_or_default() {
            b"heic" | b"heix" | b"heim" | b"heis" | b"hevc" | b"mif1" | b"msf1" => {
                kind("image", "image/heic", "heic")
            }
            b"avif" | b"avis" => kind("image", "image/avif", "avif"),
            b"qt  " => kind("video", "video/quicktime", "mov"),
            b"M4A " | b"M4B " => M4A,
            _ => MP4,
        });
    }
    // A QuickTime file may start without `ftyp`.
    if at(4, b"moov") || at(4, b"mdat") || at(4, b"wide") {
        return Ok(kind("video", "video/quicktime", "mov"));
    }
    Ok(match head {
        _ if at(0, b"\x89PNG\r\n\x1a\n") => kind("image", "image/png", "png"),
        _ if at(0, b"\xff\xd8\xff") => kind("image", "image/jpeg", "jpg"),
        _ if at(0, b"GIF8") => kind("image", "image/gif", "gif"),
        _ if at(0, b"RIFF") && at(8, b"WEBP") => kind("image", "image/webp", "webp"),
        _ if at(0, b"II*\0") || at(0, b"MM\0*") => kind("image", "image/tiff", "tiff"),
        _ if at(0, b"RIFF") && at(8, b"WAVE") => kind("audio", "audio/wav", "wav"),
        _ if at(0, b"FORM") && (at(8, b"AIFF") || at(8, b"AIFC")) => {
            kind("audio", "audio/aiff", "aiff")
        }
        _ if at(0, b"fLaC") => kind("audio", "audio/flac", "flac"),
        _ if at(0, b"caff") => kind("audio", "audio/x-caf", "caf"),
        _ if at(0, b"ID3") => kind("audio", "audio/mpeg", "mp3"),
        [0xff, b, ..] if b & 0xf6 == 0xf0 => kind("audio", "audio/aac", "aac"),
        [0xff, b, ..] if b & 0xe0 == 0xe0 && b & 0x06 != 0 => kind("audio", "audio/mpeg", "mp3"),
        _ if at(0, b"BM") => kind("image", "image/bmp", "bmp"),
        _ if at(0, b"\x1a\x45\xdf\xa3") => {
            return Err("WebM and Matroska do not play on iPhone: convert it to MP4 (H.264, AAC)");
        }
        _ if at(0, b"OggS") => return Err("Ogg does not play on iPhone: convert it to M4A or MP3"),
        _ if head.starts_with(b"<svg") || head.starts_with(b"<?xml") => {
            return Err("SVG is not a picture file here: convert it to PNG, or use html_render");
        }
        _ => return Err("not an image, a video or an audio file"),
    })
}

/// What an MP4 or QuickTime header says.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Movie {
    pub duration_ms: Option<u64>,
    /// Displayed size of the first video track, rotation applied.
    pub size: Option<(u32, u32)>,
    pub video: bool,
    pub audio: bool,
}

/// Name and body of each box of `b`.
fn boxes(mut b: &[u8]) -> Vec<(&[u8], &[u8])> {
    let mut out = Vec::new();
    while b.len() >= 8 {
        let short = u32::from_be_bytes([b[0], b[1], b[2], b[3]]) as u64;
        let (head, size) = match short {
            1 if b.len() >= 16 => (
                16,
                u64::from_be_bytes(b[8..16].try_into().unwrap_or_default()),
            ),
            0 => (8, b.len() as u64),
            n => (8, n),
        };
        let Some(body) = usize::try_from(size).ok().and_then(|end| b.get(head..end)) else {
            break;
        };
        out.push((&b[4..8], body));
        b = &b[head + body.len()..];
    }
    out
}

fn child<'a>(b: &'a [u8], name: &[u8]) -> Option<&'a [u8]> {
    boxes(b).into_iter().find(|(n, _)| *n == name).map(|x| x.1)
}

fn be32(b: &[u8], at: usize) -> Option<u32> {
    Some(u32::from_be_bytes(b.get(at..at + 4)?.try_into().ok()?))
}

fn parse_moov(moov: &[u8]) -> Movie {
    let mut m = Movie::default();
    if let Some(h) = child(moov, b"mvhd") {
        let (scale, units) = if h.first() == Some(&1) {
            let units = (be32(h, 24), be32(h, 28));
            let units = units
                .0
                .zip(units.1)
                .map(|(a, b)| (a as u64) << 32 | b as u64);
            (be32(h, 20), units)
        } else {
            (be32(h, 12), be32(h, 16).map(u64::from))
        };
        m.duration_ms = scale
            .zip(units)
            .filter(|(s, u)| *s > 0 && *u > 0 && *u != u64::from(u32::MAX))
            .map(|(s, u)| (u as u128 * 1000 / s as u128) as u64);
    }
    for (_, trak) in boxes(moov).into_iter().filter(|(n, _)| *n == b"trak") {
        let handler = child(trak, b"mdia")
            .and_then(|b| child(b, b"hdlr"))
            .and_then(|b| b.get(8..12));
        match handler {
            Some(b"soun") => m.audio = true,
            Some(b"vide") if !m.video => {
                m.video = true;
                let Some(h) = child(trak, b"tkhd") else {
                    continue;
                };
                // Version 1 has 64-bit dates and duration: 12 bytes more before the matrix.
                let base = if h.first() == Some(&1) { 52 } else { 40 };
                let (Some(a), Some(b)) = (be32(h, base), be32(h, base + 4)) else {
                    continue;
                };
                let (Some(w), Some(hh)) = (be32(h, base + 36), be32(h, base + 40)) else {
                    continue;
                };
                let (w, hh) = (w >> 16, hh >> 16);
                let turned = a == 0 && b != 0;
                m.size = (w > 0 && hh > 0).then_some(if turned { (hh, w) } else { (w, hh) });
            }
            _ => {}
        }
    }
    m
}

/// Reads the `moov` box of a file, wherever it is.
pub(crate) fn movie(path: &Path) -> Option<Movie> {
    let mut f = std::fs::File::open(path).ok()?;
    let len = f.metadata().ok()?.len();
    let mut at = 0u64;
    while at.checked_add(8).is_some_and(|end| end <= len) {
        f.seek(SeekFrom::Start(at)).ok()?;
        let mut h = [0u8; 16];
        let n = (len - at).min(16) as usize;
        f.read_exact(&mut h[..n]).ok()?;
        let short = u32::from_be_bytes([h[0], h[1], h[2], h[3]]) as u64;
        let (head, size) = match short {
            1 => (16, u64::from_be_bytes(h[8..].try_into().ok()?)),
            0 => (8, len - at),
            s => (8, s),
        };
        if size < head {
            return None;
        }
        if &h[4..8] == b"moov" {
            let body = size - head;
            if body > MOOV_MAX {
                return None;
            }
            f.seek(SeekFrom::Start(at + head)).ok()?;
            let mut buf = vec![0u8; body as usize];
            f.read_exact(&mut buf).ok()?;
            return Some(parse_moov(&buf));
        }
        at = at.checked_add(size)?;
    }
    None
}

/// Output of a system tool, `None` when it is missing, fails or takes too long.
async fn tool(name: &str, args: &[&std::ffi::OsStr]) -> Option<Vec<u8>> {
    let run = Command::new(name)
        .args(args)
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .kill_on_drop(true)
        .output();
    let out = tokio::time::timeout(TOOL_TIMEOUT, run).await.ok()?.ok()?;
    out.status.success().then_some(out.stdout)
}

macro_rules! os {
    ($($a:expr),* $(,)?) => { &[$(std::ffi::OsStr::new($a)),*] };
}

/// Length of an audio file.
pub(crate) async fn audio_duration(path: &Path) -> Option<u64> {
    let seconds = match tool("/usr/bin/afinfo", os![path]).await {
        Some(out) => {
            let text = String::from_utf8_lossy(&out).into_owned();
            let line = text.lines().find(|l| l.contains("estimated duration"))?;
            line.split_whitespace()
                .find_map(|w| w.parse::<f64>().ok())?
        }
        None => {
            let show = "format=duration";
            let out = tool(
                "ffprobe",
                os!["-v", "error", "-show_entries", show, "-of", "csv=p=0", path],
            )
            .await?;
            String::from_utf8_lossy(&out).trim().parse().ok()?
        }
    };
    (seconds > 0.0).then_some((seconds * 1000.0) as u64)
}

/// The sound of a file as mono 16-bit samples at `rate`, written to `out` as a WAV.
pub(crate) async fn to_wav(path: &Path, rate: u32, out: &Path) -> bool {
    let format = format!("LEI16@{rate}");
    let native = os!["-f", "WAVE", "-d", &format, "-c", "1", path, out];
    if tool("/usr/bin/afconvert", native).await.is_some() {
        return true;
    }
    let rate = rate.to_string();
    let other = os![
        "-v",
        "error",
        "-y",
        "-i",
        path,
        "-vn",
        "-ac",
        "1",
        "-ar",
        &rate,
        "-c:a",
        "pcm_s16le",
        out
    ];
    tool("ffmpeg", other).await.is_some()
}

/// Samples of a WAV this module wrote.
pub(crate) fn samples(wav: &[u8]) -> Vec<i16> {
    let mut at = 12;
    while let Some(h) = wav.get(at..at + 8) {
        let size = u32::from_le_bytes([h[4], h[5], h[6], h[7]]) as usize;
        if &h[..4] == b"data" {
            let end = (at + 8).saturating_add(size).min(wav.len());
            return wav[at + 8..end]
                .as_chunks::<2>()
                .0
                .iter()
                .map(|c| i16::from_le_bytes(*c))
                .collect();
        }
        at = at.saturating_add(8 + size + (size & 1));
    }
    Vec::new()
}

/// [`PEAKS`] levels from 0 to 100, the loudest at 100.
pub(crate) fn peaks(samples: &[i16]) -> Vec<u8> {
    if samples.is_empty() {
        return Vec::new();
    }
    let level = |c: &[i16]| {
        let sum: f64 = c.iter().map(|s| f64::from(*s) * f64::from(*s)).sum();
        (sum / c.len() as f64).sqrt()
    };
    let size = samples.len().div_ceil(PEAKS);
    let levels: Vec<f64> = samples.chunks(size).map(level).collect();
    let top = levels.iter().copied().fold(1.0, f64::max);
    levels.iter().map(|l| (l / top * 100.0) as u8).collect()
}

pub(crate) async fn waveform(path: &Path, duration_ms: Option<u64>, work: &Path) -> Vec<u8> {
    if duration_ms.is_none_or(|d| d > WAVEFORM_MAX_MS) {
        return Vec::new();
    }
    let wav = work.join("wave.wav");
    if !to_wav(path, 8000, &wav).await {
        return Vec::new();
    }
    peaks(&samples(&std::fs::read(&wav).unwrap_or_default()))
}

/// A still picture of a video, as JPEG.
pub(crate) async fn poster(path: &Path, work: &Path) -> Option<Vec<u8>> {
    let out = work.join("poster.jpg");
    let quick = os!["-t", "-s", POSTER_PX, "-o", work, path];
    if tool("/usr/bin/qlmanage", quick).await.is_some() {
        let mut name = path.file_name()?.to_os_string();
        name.push(".png");
        let png = work.join(name);
        let jpeg = os![
            "-s",
            "format",
            "jpeg",
            "-s",
            "formatOptions",
            "75",
            &png,
            "--out",
            &out
        ];
        if png.is_file() && tool("/usr/bin/sips", jpeg).await.is_some() {
            return std::fs::read(&out).ok();
        }
    }
    let scale = format!("scale='min({POSTER_PX},iw)':-2");
    let other = os![
        "-v",
        "error",
        "-y",
        "-i",
        path,
        "-frames:v",
        "1",
        "-vf",
        &scale,
        &out
    ];
    tool("ffmpeg", other).await?;
    std::fs::read(&out).ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_type_comes_from_the_bytes() {
        let t = |b: &[u8]| sniff(b).map(|k| k.mime);
        assert_eq!(t(b"\x89PNG\r\n\x1a\n...."), Ok("image/png"));
        assert_eq!(t(b"\0\0\0\x18ftypisom...."), Ok("video/mp4"));
        assert_eq!(t(b"\0\0\0\x18ftypqt  ...."), Ok("video/quicktime"));
        assert_eq!(t(b"\0\0\0\x18ftypM4A ...."), Ok("audio/mp4"));
        assert_eq!(t(b"\0\0\0\x18ftypheic...."), Ok("image/heic"));
        assert_eq!(t(b"RIFF....WAVEfmt "), Ok("audio/wav"));
        assert_eq!(t(b"RIFF....WEBPVP8 "), Ok("image/webp"));
        assert_eq!(t(b"ID3\x04"), Ok("audio/mpeg"));
        assert_eq!(t(&[0xff, 0xfb, 0x90]), Ok("audio/mpeg"));
        assert_eq!(t(&[0xff, 0xf1, 0x50]), Ok("audio/aac"));
        for bad in [
            &b"\x1a\x45\xdf\xa3webm"[..],
            b"OggS",
            b"<svg xmlns",
            b"#!/bin/sh",
            b"%PDF-1.7",
            b"",
        ] {
            assert!(sniff(bad).is_err(), "{bad:?}");
        }
    }

    fn boxed(name: &[u8], body: &[u8]) -> Vec<u8> {
        let mut b = ((body.len() + 8) as u32).to_be_bytes().to_vec();
        b.extend(name);
        b.extend(body);
        b
    }

    /// A header with one video track of 1920 by 1080, turned a quarter when `turned`.
    pub(crate) fn moov(turned: bool) -> Vec<u8> {
        let mut mvhd = vec![0u8; 100];
        mvhd[12..16].copy_from_slice(&600u32.to_be_bytes());
        mvhd[16..20].copy_from_slice(&2520u32.to_be_bytes());
        let mut tkhd = vec![0u8; 84];
        let at = if turned { 44 } else { 40 };
        tkhd[at..at + 4].copy_from_slice(&0x1_0000u32.to_be_bytes());
        tkhd[76..80].copy_from_slice(&(1920u32 << 16).to_be_bytes());
        tkhd[80..84].copy_from_slice(&(1080u32 << 16).to_be_bytes());
        let hdlr = boxed(b"hdlr", b"\0\0\0\0\0\0\0\0vide\0\0\0\0");
        let trak = [boxed(b"tkhd", &tkhd), boxed(b"mdia", &hdlr)].concat();
        boxed(
            b"moov",
            &[boxed(b"mvhd", &mvhd), boxed(b"trak", &trak)].concat(),
        )
    }

    #[test]
    fn a_movie_header_gives_the_displayed_size_and_the_length() {
        let dir = tempfile::tempdir().unwrap();
        for (turned, size) in [(false, (1920, 1080)), (true, (1080, 1920))] {
            let path = dir.path().join("a.mp4");
            let file = [
                boxed(b"ftyp", b"isom\0\0\0\0"),
                boxed(b"mdat", &[0; 64]),
                moov(turned),
            ]
            .concat();
            std::fs::write(&path, file).unwrap();
            let m = movie(&path).unwrap();
            assert_eq!((m.duration_ms, m.size), (Some(4200), Some(size)));
            assert!(m.video && !m.audio);
        }
        // Damaged sizes end the read, they never loop or panic.
        let path = dir.path().join("bad.mp4");
        for bad in [
            &b"\0\0\0\x02ftyp"[..],
            b"\0\0\0\x01mdat\xff\xff\xff\xff\xff\xff\xff\xff",
        ] {
            std::fs::write(&path, bad).unwrap();
            assert_eq!(movie(&path), None);
        }
    }

    #[test]
    fn peaks_follow_the_loudness() {
        let quiet = vec![100i16; 4800];
        let loud = vec![10_000i16; 4800];
        let p = peaks(&[quiet, loud].concat());
        assert_eq!(p.len(), PEAKS);
        assert_eq!((p[0], p[PEAKS - 1]), (1, 100));
        assert!(peaks(&[]).is_empty());
        assert!(peaks(&[0; 100]).iter().all(|v| *v == 0));
    }

    /// One second of a low tone, then one second of the same tone ten times louder.
    #[cfg(target_os = "macos")]
    fn tone() -> Vec<u8> {
        let mut data = Vec::new();
        for i in 0..88_200u32 {
            let level = if i < 44_100 { 2_000.0 } else { 20_000.0 };
            let v = (f64::from(i) * 440.0 * std::f64::consts::TAU / 44_100.0).sin() * level;
            data.extend((v as i16).to_le_bytes());
        }
        let mut wav = b"RIFF".to_vec();
        wav.extend((36 + data.len() as u32).to_le_bytes());
        wav.extend(b"WAVEfmt \x10\0\0\0\x01\0\x01\0");
        wav.extend(44_100u32.to_le_bytes());
        wav.extend(88_200u32.to_le_bytes());
        wav.extend(b"\x02\0\x10\0data");
        wav.extend((data.len() as u32).to_le_bytes());
        wav.extend(data);
        wav
    }

    #[cfg(target_os = "macos")]
    #[tokio::test]
    async fn a_real_sound_file_gives_its_length_and_waveform() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("tone.wav");
        std::fs::write(&path, tone()).unwrap();
        let ms = audio_duration(&path).await;
        assert_eq!(ms, Some(2000));
        let p = waveform(&path, ms, dir.path()).await;
        assert_eq!(p.len(), PEAKS);
        assert!(p[2] < 20 && p[PEAKS - 3] > 80, "{p:?}");
    }

    /// Needs `ffmpeg` to make the film: `cargo test -p fondation-remote a_real_film -- --ignored`.
    #[tokio::test]
    #[ignore = "needs ffmpeg"]
    async fn a_real_film_gives_its_size_length_and_poster() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("film.mp4");
        let args = os![
            "-v",
            "error",
            "-f",
            "lavfi",
            "-i",
            "testsrc=d=2:s=640x360",
            "-f",
            "lavfi",
            "-i",
            "sine=d=2",
            "-pix_fmt",
            "yuv420p",
            "-c:v",
            "libx264",
            "-c:a",
            "aac",
            &path,
        ];
        assert!(tool("ffmpeg", args).await.is_some());
        let m = movie(&path).unwrap();
        assert!(m.video && m.audio, "{m:?}");
        assert_eq!(m.size, Some((640, 360)));
        assert!((1990..2100).contains(&m.duration_ms.unwrap()), "{m:?}");
        let work = dir.path().join("work");
        std::fs::create_dir(&work).unwrap();
        let poster = poster(&path, &work).await.expect("a poster");
        assert_eq!(sniff(&poster).unwrap().mime, "image/jpeg");
        assert_eq!(waveform(&path, m.duration_ms, &work).await.len(), PEAKS);
    }
}
