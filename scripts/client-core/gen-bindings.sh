#!/usr/bin/env bash
# Generates the uniffi bindings of fondation-client-core.
#   gen-bindings.sh <kotlin|csharp> <out-dir>
# Env: PROFILE=debug|release (default debug) selects the cdylib the bindings are read from.
# Kotlin uses this crate's own uniffi-bindgen (uniffi =0.28.3). C# needs uniffi-bindgen-cs:
#   cargo install uniffi-bindgen-cs --git https://github.com/NordSecurity/uniffi-bindgen-cs --tag v0.9.2+v0.28.3
set -euo pipefail

if [ $# -ne 2 ]; then
  echo "usage: $0 <kotlin|csharp> <out-dir>" >&2
  exit 2
fi
lang=$1
out=$2
repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
profile=${PROFILE:-debug}

case "$lang" in kotlin | csharp) ;; *)
  echo "unknown language: $lang (kotlin or csharp)" >&2
  exit 2
  ;;
esac

cd "$repo"
flags=()
[ "$profile" = release ] && flags+=(--release)
cargo build -p fondation-client-core "${flags[@]}"

case "$(uname -s)" in
  Darwin) libname=libfondation_client_core.dylib ;;
  MINGW* | MSYS* | CYGWIN*) libname=fondation_client_core.dll ;;
  *) libname=libfondation_client_core.so ;;
esac
lib="$(cargo metadata --format-version 1 --no-deps | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["target_directory"])')/$profile/$libname"
[ -f "$lib" ] || { echo "library not found: $lib" >&2; exit 1; }

mkdir -p "$out"
case "$lang" in
  kotlin)
    cargo run -q -p fondation-client-core "${flags[@]}" --bin uniffi-bindgen -- \
      generate --library "$lib" --language kotlin --out-dir "$out"
    ;;
  csharp)
    command -v uniffi-bindgen-cs >/dev/null || {
      echo "uniffi-bindgen-cs is not installed (see the header of this script)" >&2
      exit 1
    }
    uniffi-bindgen-cs --library "$lib" --out-dir "$out"
    ;;
esac
echo "library: $lib"
find "$out" -type f -newer "$lib" -print 2>/dev/null || find "$out" -type f -print
