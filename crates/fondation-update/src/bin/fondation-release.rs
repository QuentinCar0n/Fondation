//! Release tooling: key generation, signed `fondationd` manifests and Sparkle appcasts.
//!
//! The private key is read from a file (`--key-file`) or an environment variable
//! (`--key-env`, default `UPDATE_SIGNING_KEY`). It is never printed.

use std::path::{Path, PathBuf};

use clap::{Parser, Subcommand};
use fondation_update::{
    Channel, MANIFEST_ASSET, MANIFEST_SIG_ASSET, Manifest, PRODUCT, decode_public_key,
    generate_signing_key, public_key_b64, secret_to_b64, sha256_hex, sign_artifact, sign_bytes,
    signing_key_from_b64, verify_manifest,
};

#[derive(Parser)]
#[command(
    name = "fondation-release",
    version,
    about = "Fondation release signing tool"
)]
struct Cli {
    #[command(subcommand)]
    command: Cmd,
}

#[derive(clap::Args, Clone)]
struct KeyArgs {
    /// File holding the base64 private key.
    #[arg(long)]
    key_file: Option<PathBuf>,
    /// Environment variable holding the base64 private key.
    #[arg(long, default_value = "UPDATE_SIGNING_KEY")]
    key_env: String,
}

#[derive(Subcommand)]
enum Cmd {
    /// Generate a new Ed25519 key pair into a directory (private key file mode 0600).
    Keygen {
        #[arg(long)]
        out_dir: PathBuf,
    },
    /// Print the public key of a private key.
    Pubkey {
        #[command(flatten)]
        key: KeyArgs,
    },
    /// Print the base64 Ed25519 signature of a file (Sparkle `sparkle:edSignature`).
    SignFile {
        #[command(flatten)]
        key: KeyArgs,
        file: PathBuf,
    },
    /// Write `fondationd-manifest.json` and its `.sig` for a release.
    Manifest {
        #[command(flatten)]
        key: KeyArgs,
        #[arg(long)]
        version: String,
        #[arg(long, default_value = "stable")]
        channel: String,
        #[arg(long)]
        minimum_version: Option<String>,
        #[arg(long)]
        notes_url: Option<String>,
        /// `target=path[=url]`; url defaults to the file name (asset next to the manifest).
        #[arg(long = "artifact", required = true)]
        artifacts: Vec<String>,
        #[arg(long)]
        out_dir: PathBuf,
    },
    /// Verify a manifest and its signature with a public key.
    VerifyManifest {
        #[arg(long)]
        pubkey: String,
        #[arg(long)]
        manifest: PathBuf,
        #[arg(long)]
        signature: Option<PathBuf>,
    },
    /// Write a Sparkle 2 appcast with one EdDSA-signed item.
    Appcast {
        #[command(flatten)]
        key: KeyArgs,
        #[arg(long)]
        version: String,
        /// CFBundleVersion of the app (Sparkle compares this number).
        #[arg(long)]
        build: String,
        #[arg(long)]
        archive: PathBuf,
        /// Download URL of the archive.
        #[arg(long)]
        url: String,
        #[arg(long, default_value = "15.0")]
        minimum_system_version: String,
        #[arg(long)]
        notes_url: Option<String>,
        #[arg(long, default_value = "stable")]
        channel: String,
        #[arg(long)]
        out: PathBuf,
    },
}

fn fail(msg: impl AsRef<str>) -> ! {
    eprintln!("error: {}", msg.as_ref());
    std::process::exit(1)
}

fn load_key(k: &KeyArgs) -> ed25519_dalek::SigningKey {
    let raw = match &k.key_file {
        Some(p) => std::fs::read_to_string(p)
            .unwrap_or_else(|e| fail(format!("cannot read key file {}: {e}", p.display()))),
        None => std::env::var(&k.key_env)
            .unwrap_or_else(|_| fail(format!("set {} or pass --key-file", k.key_env))),
    };
    signing_key_from_b64(&raw).unwrap_or_else(|e| fail(e))
}

fn write_private(path: &Path, contents: &str) {
    use std::io::Write;
    let mut opts = std::fs::OpenOptions::new();
    opts.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600);
    }
    let mut f = opts.open(path).unwrap_or_else(|e| {
        fail(format!(
            "cannot create {} (already exists?): {e}",
            path.display()
        ))
    });
    // The file is still empty: restrict it before the key goes in.
    #[cfg(windows)]
    if let Err(e) = fondation_platform::secret_file::restrict(path) {
        drop(f);
        let _ = std::fs::remove_file(path);
        fail(e.to_string());
    }
    f.write_all(contents.as_bytes())
        .unwrap_or_else(|e| fail(e.to_string()));
}

fn xml_escape(s: &str) -> String {
    s.replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&quot;")
}

fn rfc2822_now() -> String {
    // Seconds since epoch formatted without extra crates (UTC).
    let secs = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0) as i64;
    let days = secs.div_euclid(86_400);
    let rem = secs.rem_euclid(86_400);
    let (h, m, s) = (rem / 3600, (rem % 3600) / 60, rem % 60);
    // Civil from days (Howard Hinnant).
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let mut y = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let mo = if mp < 10 { mp + 3 } else { mp - 9 };
    if mo <= 2 {
        y += 1;
    }
    let wd = ["Thu", "Fri", "Sat", "Sun", "Mon", "Tue", "Wed"][days.rem_euclid(7) as usize];
    let mn = [
        "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
    ][(mo - 1) as usize];
    format!("{wd}, {d:02} {mn} {y} {h:02}:{m:02}:{s:02} +0000")
}

fn main() {
    let cli = Cli::parse();
    match cli.command {
        Cmd::Keygen { out_dir } => {
            std::fs::create_dir_all(&out_dir).unwrap_or_else(|e| fail(e.to_string()));
            let key = generate_signing_key();
            write_private(&out_dir.join("update-signing-key"), &secret_to_b64(&key));
            let pubkey = public_key_b64(&key);
            std::fs::write(out_dir.join("update-public-key.txt"), format!("{pubkey}\n"))
                .unwrap_or_else(|e| fail(e.to_string()));
            println!("{pubkey}");
        }
        Cmd::Pubkey { key } => println!("{}", public_key_b64(&load_key(&key))),
        Cmd::SignFile { key, file } => {
            let bytes =
                std::fs::read(&file).unwrap_or_else(|e| fail(format!("{}: {e}", file.display())));
            println!("{}", sign_bytes(&load_key(&key), &bytes));
        }
        Cmd::Manifest {
            key,
            version,
            channel,
            minimum_version,
            notes_url,
            artifacts,
            out_dir,
        } => {
            let sk = load_key(&key);
            let channel: Channel = channel.parse().unwrap_or_else(|e: String| fail(e));
            let version = version.trim_start_matches('v').to_string();
            let mut entries = Vec::new();
            for spec in &artifacts {
                let mut parts = spec.splitn(3, '=');
                let (Some(target), Some(path)) = (parts.next(), parts.next()) else {
                    fail(format!(
                        "bad --artifact '{spec}', expected target=path[=url]"
                    ))
                };
                let path = PathBuf::from(path);
                let bytes = std::fs::read(&path)
                    .unwrap_or_else(|e| fail(format!("{}: {e}", path.display())));
                let url = parts.next().map(str::to_string).unwrap_or_else(|| {
                    path.file_name()
                        .map(|n| n.to_string_lossy().into_owned())
                        .unwrap_or_default()
                });
                entries.push(sign_artifact(&sk, &bytes, &version, target, &url));
            }
            let manifest = Manifest {
                product: PRODUCT.into(),
                version: version.clone(),
                channel: Some(channel),
                minimum_version,
                published_at: Some(rfc2822_now()),
                notes_url,
                artifacts: entries,
            };
            let bytes = serde_json::to_vec_pretty(&manifest).expect("serialize manifest");
            std::fs::create_dir_all(&out_dir).unwrap_or_else(|e| fail(e.to_string()));
            std::fs::write(out_dir.join(MANIFEST_ASSET), &bytes)
                .unwrap_or_else(|e| fail(e.to_string()));
            std::fs::write(
                out_dir.join(MANIFEST_SIG_ASSET),
                format!("{}\n", sign_bytes(&sk, &bytes)),
            )
            .unwrap_or_else(|e| fail(e.to_string()));
            println!(
                "wrote {} ({} artifacts) and {}",
                out_dir.join(MANIFEST_ASSET).display(),
                manifest.artifacts.len(),
                MANIFEST_SIG_ASSET
            );
        }
        Cmd::VerifyManifest {
            pubkey,
            manifest,
            signature,
        } => {
            decode_public_key(&pubkey).unwrap_or_else(|e| fail(e));
            let bytes = std::fs::read(&manifest).unwrap_or_else(|e| fail(e.to_string()));
            let sig_path =
                signature.unwrap_or_else(|| PathBuf::from(format!("{}.sig", manifest.display())));
            let sig = std::fs::read_to_string(&sig_path)
                .unwrap_or_else(|e| fail(format!("{}: {e}", sig_path.display())));
            let m = verify_manifest(&bytes, sig.trim(), &pubkey).unwrap_or_else(|e| fail(e));
            println!(
                "OK {} {} ({} artifacts)",
                m.product,
                m.version,
                m.artifacts.len()
            );
        }
        Cmd::Appcast {
            key,
            version,
            build,
            archive,
            url,
            minimum_system_version,
            notes_url,
            channel,
            out,
        } => {
            let sk = load_key(&key);
            let bytes = std::fs::read(&archive)
                .unwrap_or_else(|e| fail(format!("{}: {e}", archive.display())));
            let sig = sign_bytes(&sk, &bytes);
            let channel: Channel = channel.parse().unwrap_or_else(|e: String| fail(e));
            let channel_tag = if channel == Channel::Beta {
                "\n      <sparkle:channel>beta</sparkle:channel>"
            } else {
                ""
            };
            let notes = notes_url
                .map(|n| {
                    format!(
                        "\n      <sparkle:releaseNotesLink>{}</sparkle:releaseNotesLink>",
                        xml_escape(&n)
                    )
                })
                .unwrap_or_default();
            let xml = format!(
                r#"<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Fondation</title>
    <item>
      <title>Version {v}</title>
      <pubDate>{date}</pubDate>
      <sparkle:version>{build}</sparkle:version>
      <sparkle:shortVersionString>{v}</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>{minsys}</sparkle:minimumSystemVersion>{channel_tag}{notes}
      <enclosure url="{url}" length="{len}" type="application/octet-stream" sparkle:edSignature="{sig}"/>
    </item>
  </channel>
</rss>
"#,
                v = xml_escape(version.trim_start_matches('v')),
                date = rfc2822_now(),
                build = xml_escape(&build),
                minsys = xml_escape(&minimum_system_version),
                url = xml_escape(&url),
                len = bytes.len(),
            );
            std::fs::write(&out, xml).unwrap_or_else(|e| fail(e.to_string()));
            println!("wrote {} (sha256 {})", out.display(), sha256_hex(&bytes));
        }
    }
}
