//! The core never names an extension (plan, Global Constraints). `scripts/check-core-deps.sh`
//! checks the whole dependency tree; this test fails fast on a direct dependency.

const FORBIDDEN: &[&str] = &[
    "fondation-bots",
    "fondation-automations",
    "fondation-usage",
    "fondation-browser",
    "fondation-stream",
    "fondation-ext-jumpspace",
    "jumpspace-policy",
];

#[test]
fn runtime_has_no_extension_deps() {
    let manifest: toml::Table = include_str!("../Cargo.toml").parse().unwrap();
    for section in ["dependencies", "dev-dependencies", "build-dependencies"] {
        let Some(deps) = manifest.get(section).and_then(|d| d.as_table()) else {
            continue;
        };
        for name in deps.keys() {
            assert!(
                !FORBIDDEN.contains(&name.as_str()),
                "fondation-runtime [{section}] names the extension crate {name}"
            );
        }
    }
}
