//! ONNX Runtime's static library calls `__isPlatformVersionAtLeast` (CoreML availability checks),
//! which lives in clang's compiler runtime and is not linked by rustc: link `clang_rt.osx`.

fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    let embeddings = std::env::var_os("CARGO_FEATURE_EMBEDDINGS").is_some();
    let macos = std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("macos");
    if !embeddings || !macos {
        return;
    }
    let Ok(out) = std::process::Command::new("clang")
        .arg("--print-resource-dir")
        .output()
    else {
        return;
    };
    let dir = String::from_utf8_lossy(&out.stdout).trim().to_string();
    let lib = std::path::Path::new(&dir).join("lib/darwin");
    if lib.join("libclang_rt.osx.a").is_file() {
        println!("cargo:rustc-link-search=native={}", lib.display());
        println!("cargo:rustc-link-lib=static=clang_rt.osx");
    }
}
