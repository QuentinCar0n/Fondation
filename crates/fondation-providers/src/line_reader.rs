//! Line reader for agent CLI stdout (JSON lines).
//!
//! `tokio::io::Lines` fails on the first line that is not valid UTF-8 (a tool result with binary
//! bytes, a split multi-byte character) and has no size bound. A read loop that stops there leaves
//! the CLI alive with nobody reading its pipe: the CLI blocks on a full stdout and the turn never
//! ends. This reader decodes lossily, skips oversized lines, and only stops at EOF or a real I/O
//! error.

use tokio::io::{AsyncBufRead, AsyncBufReadExt, AsyncReadExt};

/// Largest line kept (a big file read or tool result fits; a runaway line without `\n` does not).
pub const MAX_LINE_BYTES: usize = 64 * 1024 * 1024;

/// Reads the next line (without its `\n` or `\r\n`), decoding invalid UTF-8 lossily. Lines longer
/// than `max` are skipped whole. `Ok(None)` at EOF.
pub async fn next_line_lossy<R>(
    reader: &mut R,
    buf: &mut Vec<u8>,
    max: usize,
) -> std::io::Result<Option<String>>
where
    R: AsyncBufRead + Unpin,
{
    let mut skipped = 0;
    next_line_counted(reader, buf, max, &mut skipped).await
}

/// [`next_line_lossy`] that adds one to `skipped` for each oversized line it drops, so the caller
/// can tell the user a message was lost.
pub async fn next_line_counted<R>(
    reader: &mut R,
    buf: &mut Vec<u8>,
    max: usize,
    skipped: &mut usize,
) -> std::io::Result<Option<String>>
where
    R: AsyncBufRead + Unpin,
{
    loop {
        buf.clear();
        let n = (&mut *reader)
            .take(max as u64 + 1)
            .read_until(b'\n', buf)
            .await?;
        if n == 0 {
            return Ok(None);
        }
        let complete = buf.last() == Some(&b'\n');
        if complete || buf.len() <= max {
            if complete {
                buf.pop();
                if buf.last() == Some(&b'\r') {
                    buf.pop();
                }
            }
            return Ok(Some(String::from_utf8_lossy(buf).into_owned()));
        }
        // Oversized: drop the rest of this line, then go on with the next one.
        tracing::warn!(max_bytes = max, "provider_stdout_line_too_long_skipped");
        *skipped += 1;
        loop {
            buf.clear();
            let n = (&mut *reader)
                .take(max as u64)
                .read_until(b'\n', buf)
                .await?;
            if n == 0 {
                return Ok(None);
            }
            if buf.last() == Some(&b'\n') {
                break;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::BufReader;

    async fn all(input: &[u8], max: usize) -> Vec<String> {
        let mut r = BufReader::new(input);
        let mut buf = Vec::new();
        let mut out = Vec::new();
        while let Some(l) = next_line_lossy(&mut r, &mut buf, max).await.unwrap() {
            out.push(l);
        }
        out
    }

    #[tokio::test]
    async fn invalid_utf8_does_not_stop_the_stream() {
        let input = b"{\"a\":1}\n\xff\xfe broken\n{\"b\":2}\r\n";
        let lines = all(input, 1024).await;
        assert_eq!(lines.len(), 3);
        assert_eq!(lines[0], "{\"a\":1}");
        assert!(lines[1].contains("broken"));
        assert_eq!(lines[2], "{\"b\":2}");
    }

    #[tokio::test]
    async fn oversized_line_is_skipped_and_reading_continues() {
        let mut input = vec![b'x'; 100];
        input.extend_from_slice(b"\nok\nend");
        assert_eq!(all(&input, 10).await, vec!["ok", "end"]);
    }

    #[tokio::test]
    async fn oversized_lines_are_counted() {
        let mut input = vec![b'x'; 100];
        input.extend_from_slice(b"\nok\n");
        let mut r = BufReader::new(&input[..]);
        let mut buf = Vec::new();
        let mut skipped = 0;
        let first = next_line_counted(&mut r, &mut buf, 10, &mut skipped)
            .await
            .unwrap();
        assert_eq!(first.as_deref(), Some("ok"));
        assert_eq!(skipped, 1);
    }

    #[tokio::test]
    async fn line_of_exactly_max_bytes_is_kept() {
        assert_eq!(all(b"abcd\nef\n", 4).await, vec!["abcd", "ef"]);
        assert_eq!(all(b"abcd", 4).await, vec!["abcd"]);
    }
}
