# shellcheck shell=bash disable=SC2034
# Shared helpers for the version scripts. VERSION (repository root) is the single source of truth.

SEMVER_RE='^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$'

# Marketing version for Apple (X.Y.Z, no prerelease suffix).
marketing_version() { echo "${1%%-*}"; }

# Monotonic build number: (X*10000 + Y*100 + Z)*100 + n, where n is the trailing number of a
# prerelease (beta.3 -> 3, at most 98) or 99 for a final release. 0.1.0 -> 10099,
# 0.2.0-beta.1 -> 20001, 0.2.0 -> 20099. Minor and patch must stay below 100.
build_number() {
  local v="$1" core pre n ma mi pa
  core="${v%%-*}"
  pre=""
  [[ "$v" == *-* ]] && pre="${v#*-}"
  IFS=. read -r ma mi pa <<<"$core"
  if [ -n "$pre" ]; then
    n="$(grep -oE '[0-9]+$' <<<"$pre" || echo 0)"
    n=$((10#$n))
    [ "$n" -gt 98 ] && n=98
  else
    n=99
  fi
  echo $(( (ma * 10000 + mi * 100 + pa) * 100 + n ))
}

repo_root() { cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd; }

APPLE_PROJECTS=(apple/Apps/FondationMac/project.yml apple/Apps/FondationMobile/project.yml)

cargo_version() {
  awk '/^\[workspace.package\]/{s=1;next} /^\[/{s=0} s && /^version *=/{gsub(/.*= *"|".*/,"");print;exit}' "$1/Cargo.toml"
}

yml_value() { # file key
  grep -E "^[[:space:]]*$2:" "$1" | head -1 | sed -E 's/.*: *"?([^"]*)"?.*/\1/'
}
