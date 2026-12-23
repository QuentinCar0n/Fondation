//! Windows: session notes (a bot's `MEMORY.md` among them) too long for a command line. Windows
//! takes at most 32,767 UTF-16 units for the whole line, cmd.exe 8,191, and the turn cannot start
//! past that. Long notes go through a private file (`--append-system-prompt-file`, hidden in
//! `--help`): every Claude Code that takes the options Fondation passes (2.1.89 and later) has it.
//! So do all the notes of a CLI started through cmd.exe, which cannot be given a line break. No
//! other argument of a turn holds one: the MCP servers and the settings are JSON on one line, and
//! the prompt goes to stdin.

use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::OnceLock;

/// Notes longer than this go through a file.
const NOTES_ON_THE_LINE: usize = 8 * 1024;
/// Longest command line given to Windows, below its limit of 32,767 units.
const MAX_LINE: usize = 32_000;
/// The same through cmd.exe, whose limit of 8,191 covers what it makes of the line too.
const MAX_CMD_LINE: usize = 7_500;

/// Said where the longest note was cut.
const CUT_TEXT: &str = "\n[Cut here: too long to pass whole. Read the rest in the file itself, MEMORY.md for your memory.]";

/// Where the notes files go: the daemon's folder ([`use_notes_folder`]), else the temp folder.
static FOLDER: OnceLock<PathBuf> = OnceLock::new();

/// Puts the notes files of this process in a private folder of `data_dir`, emptied first: a daemon
/// that was killed left the ones of its last turns. The daemon calls it at its start.
pub fn use_notes_folder(data_dir: &Path) -> std::io::Result<()> {
    let dir = notes_folder(data_dir)?;
    match std::fs::remove_dir_all(&dir) {
        Err(e) if e.kind() != std::io::ErrorKind::NotFound => return Err(e),
        _ => {}
    }
    fondation_platform::secret_file::ensure_private_dir(&dir)?;
    let _ = FOLDER.set(dir);
    Ok(())
}

/// With its full path: the CLI opens the file from the folder of its project, not from ours.
fn notes_folder(data_dir: &Path) -> std::io::Result<PathBuf> {
    Ok(std::path::absolute(data_dir)?.join("session-notes"))
}

/// The file holding the notes of one turn, removed when dropped (the CLI reads it as it starts).
pub(crate) struct NotesFile(PathBuf);

impl NotesFile {
    fn create(text: &str) -> std::io::Result<Self> {
        let name = format!("fondation-notes-{}.md", uuid::Uuid::now_v7().simple());
        let folder = FOLDER.get().cloned().unwrap_or_else(std::env::temp_dir);
        let path = folder.join(name);
        fondation_platform::secret_file::create_private(&path, text.as_bytes())?;
        Ok(Self(path))
    }
}

impl Drop for NotesFile {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.0);
    }
}

/// UTF-16 units `arg` takes on a command line, quotes, escapes and the space before it included.
fn arg_units(arg: &str) -> usize {
    arg.chars()
        .map(|c| c.len_utf16() + usize::from(matches!(c, '"' | '\\')))
        .sum::<usize>()
        + 3
}

/// Whether `notes` stay on the command line, given the units the rest of it takes.
fn fits(notes: &str, rest: usize, max: usize) -> bool {
    notes.len() <= NOTES_ON_THE_LINE && rest + arg_units(notes) <= max
}

/// The notes in `units` at most: the longest one loses its end, never the rules after it.
fn cut(notes: &[String], units: usize) -> String {
    let mut notes = notes.to_vec();
    let total = |n: &[String]| arg_units(&n.join("\n\n"));
    if total(&notes) > units
        && let Some(i) = (0..notes.len()).max_by_key(|&i| notes[i].len())
    {
        let long = std::mem::take(&mut notes[i]);
        notes[i] = CUT_TEXT.into();
        let mut left = units.saturating_sub(total(&notes));
        let kept: String = long
            .chars()
            .take_while(|c| {
                let u = arg_units(c.encode_utf8(&mut [0; 4])) - 3;
                let ok = u <= left;
                left = left.saturating_sub(u);
                ok
            })
            .collect();
        notes[i] = kept + CUT_TEXT;
    }
    notes.join("\n\n")
}

/// The arguments giving `notes` to the CLI of `cmd` (which has its first arguments), when `others`
/// follow. The file, if any, must live until the CLI has started.
pub(crate) fn args(
    cmd: &Command,
    notes: &[String],
    others: &[String],
) -> (Option<String>, Option<NotesFile>) {
    if notes.is_empty() {
        return (None, None);
    }
    let program = cmd.get_program();
    let batch = crate::agent_process::is_batch(Path::new(program));
    let max = if batch { MAX_CMD_LINE } else { MAX_LINE };
    const OPTION: &str = "--append-system-prompt";
    let rest = std::iter::once(program)
        .chain(cmd.get_args())
        .map(|a| arg_units(&a.to_string_lossy()))
        .chain(others.iter().map(|a| arg_units(a)))
        .sum::<usize>()
        + OPTION.len()
        + 1;
    let text = notes.join("\n\n");
    if !batch && fits(&text, rest, max) {
        return (Some(format!("{OPTION}={text}")), None);
    }
    match NotesFile::create(&text) {
        Ok(file) => (
            Some(format!("{OPTION}-file={}", file.0.display())),
            Some(file),
        ),
        Err(e) => {
            tracing::warn!(error = %e, "claude_notes_file_failed");
            let room = max.saturating_sub(rest).min(NOTES_ON_THE_LINE);
            let mut text = cut(notes, room);
            if batch {
                text = text.replace(['\r', '\n'], " ");
            }
            (Some(format!("{OPTION}={text}")), None)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_whole_line_counts() {
        assert!(fits("court", 100, MAX_CMD_LINE));
        assert!(!fits("court", MAX_CMD_LINE - 5, MAX_CMD_LINE));
        assert!(!fits(&"x".repeat(NOTES_ON_THE_LINE + 1), 0, MAX_LINE));
        assert_eq!(arg_units("a \"é\\"), 5 + 2 + 3);
        assert_eq!(arg_units("🙂"), 2 + 3);
    }

    /// The files of a daemon that was killed are gone at the next start, and the new ones are
    /// private to the user.
    #[test]
    fn the_notes_folder_is_private_and_starts_empty() {
        let data = tempfile::tempdir().unwrap();
        let dir = data.path().join("session-notes");
        std::fs::create_dir(&dir).unwrap();
        std::fs::write(dir.join("fondation-notes-old.md"), "old").unwrap();
        use_notes_folder(data.path()).unwrap();
        assert_eq!(std::fs::read_dir(&dir).unwrap().count(), 0);
        let file = NotesFile::create("Tu es Zoé.").unwrap();
        assert_eq!(file.0.parent(), Some(dir.as_path()));
        assert!(fondation_platform::secret_file::is_private(&dir).unwrap());
        assert!(fondation_platform::secret_file::is_private(&file.0).unwrap());
        drop(file);
        assert_eq!(std::fs::read_dir(&dir).unwrap().count(), 0);
    }

    #[test]
    fn the_notes_folder_has_its_full_path() {
        let here = std::env::current_dir().unwrap();
        assert_eq!(
            notes_folder(Path::new("data")).unwrap(),
            here.join("data").join("session-notes")
        );
    }

    /// The longest note is cut, the ones after it stay whole and in place.
    #[test]
    fn cut_notes_keep_the_rules_and_name_the_file() {
        let notes = vec![
            "Tu es Ada.".to_string(),
            "é\"🙂".repeat(5_000),
            "Never do X.".to_string(),
        ];
        let text = cut(&notes, 4_000);
        assert!(arg_units(&text) <= 4_000 && arg_units(&text) > 3_900);
        assert!(text.starts_with("Tu es Ada.\n\né\"🙂é\"🙂"));
        assert!(text.contains("MEMORY.md"));
        assert!(text.ends_with("\n\nNever do X."));
        assert_eq!(cut(&notes[..1], 4_000), "Tu es Ada.");
    }
}
