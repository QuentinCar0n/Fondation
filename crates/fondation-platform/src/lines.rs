//! Lines written by a script or a program Fondation runs. `BufRead::lines` and
//! `tokio::io::Lines` fail on a line that is not UTF-8 (a Windows tool writing in the ANSI code
//! page, a file printed as is): a loop that stops there loses every later line, and the program
//! writes into a closed pipe. These readers decode such a line with U+FFFD and go on until the end.

use std::io::{self, BufRead, Read};

use tokio::io::{AsyncBufRead, AsyncBufReadExt};

/// `line` without its `\n` or `\r\n`, as text.
fn text(line: &[u8]) -> String {
    let line = line.strip_suffix(b"\n").unwrap_or(line);
    let line = line.strip_suffix(b"\r").unwrap_or(line);
    String::from_utf8_lossy(line).into_owned()
}

/// Every line of `reader`, until its end or an error of the pipe itself.
pub fn lossy(mut reader: impl BufRead) -> impl Iterator<Item = String> {
    let mut buf = Vec::new();
    std::iter::from_fn(move || {
        buf.clear();
        match reader.read_until(b'\n', &mut buf) {
            Ok(n) if n > 0 => Some(text(&buf)),
            _ => None,
        }
    })
}

/// Everything `reader` gives (the stderr of a program that ended).
pub fn read_text(mut reader: impl Read) -> String {
    let mut buf = Vec::new();
    // What came before an error of the pipe is still worth showing.
    let _ = reader.read_to_end(&mut buf);
    String::from_utf8_lossy(&buf).into_owned()
}

/// [`lossy`] for tokio, with the shape of `tokio::io::Lines`.
pub struct LossyLines<R> {
    reader: R,
    buf: Vec<u8>,
}

impl<R: AsyncBufRead + Unpin> LossyLines<R> {
    pub fn new(reader: R) -> Self {
        Self {
            reader,
            buf: Vec::new(),
        }
    }

    /// The next line, `None` at the end. A call that is dropped (a timeout) loses nothing: the
    /// next one goes on with the same line.
    pub async fn next_line(&mut self) -> io::Result<Option<String>> {
        self.reader.read_until(b'\n', &mut self.buf).await?;
        if self.buf.is_empty() {
            return Ok(None);
        }
        let line = text(&self.buf);
        self.buf.clear();
        Ok(Some(line))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const BYTES: &[u8] = b"un\r\nd\xE9j\xE0 vu\n\ntrois\nfin";

    #[test]
    fn a_line_that_is_not_utf8_cuts_nothing() {
        let want = ["un", "d\u{FFFD}j\u{FFFD} vu", "", "trois", "fin"];
        assert_eq!(lossy(BYTES).collect::<Vec<_>>(), want);
        assert_eq!(read_text(BYTES).lines().collect::<Vec<_>>(), want);
        tokio::runtime::Builder::new_current_thread()
            .build()
            .unwrap()
            .block_on(async {
                let mut lines = LossyLines::new(BYTES);
                let mut got = Vec::new();
                while let Some(l) = lines.next_line().await.unwrap() {
                    got.push(l);
                }
                assert_eq!(got, want);
            });
    }
}
