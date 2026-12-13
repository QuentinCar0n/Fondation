//! Embeds the release public key: `FONDATION_UPDATE_PUBKEY` from the environment wins, otherwise
//! the first non-comment line of `packaging/update-public-key.txt` (committed, public).

fn main() {
    println!("cargo:rerun-if-env-changed=FONDATION_UPDATE_PUBKEY");
    println!("cargo:rerun-if-env-changed=FONDATION_RELEASES_REPO");
    let file = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../packaging/update-public-key.txt");
    println!("cargo:rerun-if-changed={}", file.display());
    if std::env::var("FONDATION_UPDATE_PUBKEY").is_ok_and(|k| !k.trim().is_empty()) {
        return;
    }
    let Ok(raw) = std::fs::read_to_string(&file) else {
        return;
    };
    if let Some(key) = raw
        .lines()
        .map(str::trim)
        .find(|l| !l.is_empty() && !l.starts_with('#'))
    {
        // 32 bytes in base64 is 44 characters ending with '='.
        if key.len() == 44 && key.ends_with('=') {
            println!("cargo:rustc-env=FONDATION_UPDATE_PUBKEY={key}");
        } else {
            println!(
                "cargo:warning=packaging/update-public-key.txt does not hold a base64 Ed25519 public key; updates stay disabled"
            );
        }
    }
}
