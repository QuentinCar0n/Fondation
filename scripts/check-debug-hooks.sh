#!/usr/bin/env bash
# Fails when a Debug-only test hook (offscreen renders, snapshots, self-tests that quit the app)
# could run in a Release build, or runs where it can crash the app.
#
# Source checks (always), over apple/Apps/*/Sources and apple/Packages/*/Sources:
#   1. A type named *Snapshots or *Renders, and every use of it, sits inside `#if DEBUG`.
#   2. Every `runIfRequested` (definition or call) sits inside `#if DEBUG`.
#   3. `exit(...)` sits inside `#if DEBUG`, except the allowlisted perf bench exit.
#   4. No hook runs inside an `@State ... = { ... }()` initializer. SwiftUI evaluates those during
#      a view update: a render there aborts the app ("setting value during update", 2026-12-15).
#
# Binary checks (optional): pass built Release apps or executables. Fails if a hook symbol or a
# FONDATION_RENDER_* name is still in the binary.
#
#   scripts/check-debug-hooks.sh
#   scripts/check-debug-hooks.sh path/to/Release/Fondation.app path/to/Release-iphoneos/FondationMobile.app
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

python3 - "$ROOT" <<'PY'
import os, re, sys

root = sys.argv[1]
dirs = [os.path.join(root, "apple", "Apps"), os.path.join(root, "apple", "Packages")]

HOOK_TYPE = re.compile(r"\b([A-Z][A-Za-z0-9]*(?:Snapshots|Renders))\b")
RUN_IF = re.compile(r"\brunIfRequested\b")
EXIT = re.compile(r"(?<![\w.])exit\(")
# Exits that are allowed in every build: the perf bench quits only when explicitly asked.
EXIT_ALLOW = ("FONDATION_PERF_EXIT",)
COND = re.compile(r"^\s*#(if|elseif|else|endif)\b(.*)$")
STATE_INIT = re.compile(r"@State\b[^=]*=\s*\{\s*$")

def is_debug_condition(expr):
    e = expr.replace(" ", "")
    # `DEBUG`, `DEBUG&&os(macOS)`, `os(iOS)&&DEBUG`; never `!DEBUG` or `DEBUG||...`.
    if "!DEBUG" in e or "||" in e:
        return False
    return re.search(r"(^|&&|\()DEBUG($|&&|\))", e) is not None

def strip_comment(line):
    # Good enough for this check: drop `//` comments that are not inside a string literal.
    out, in_str = [], False
    i = 0
    while i < len(line):
        c = line[i]
        if c == '"' and (i == 0 or line[i - 1] != "\\"):
            in_str = not in_str
        if not in_str and line.startswith("//", i):
            break
        out.append(c)
        i += 1
    return "".join(out)

problems = []

for base in dirs:
    for dp, dn, fn in os.walk(base):
        dn[:] = [d for d in dn if d not in (".build", "Tests", "build", "DerivedData") and not d.endswith(".xcodeproj")]
        for name in fn:
            if not name.endswith(".swift"):
                continue
            path = os.path.join(dp, name)
            rel = os.path.relpath(path, root)
            with open(path, encoding="utf-8", errors="replace") as f:
                lines = f.read().split("\n")
            stack = []  # per open #if: [branch is Debug-only, condition is exactly !DEBUG]
            state_depth = None  # brace depth inside an @State initializer closure
            for no, raw in enumerate(lines, 1):
                m = COND.match(raw)
                if m:
                    kind, expr = m.group(1), m.group(2)
                    if kind == "if":
                        stack.append([is_debug_condition(expr), expr.replace(" ", "") == "!DEBUG"])
                    elif kind == "elseif":
                        if stack:
                            stack[-1] = [is_debug_condition(expr), False]
                    elif kind == "else":
                        if stack:
                            # The `#else` of `#if !DEBUG` is Debug-only; any other `#else` is not.
                            stack[-1] = [stack[-1][1], False]
                    elif kind == "endif":
                        if stack:
                            stack.pop()
                    continue
                code = strip_comment(raw)
                in_debug = any(frame[0] for frame in stack)
                hits = []
                if HOOK_TYPE.search(code):
                    hits.append("hook type " + HOOK_TYPE.search(code).group(1))
                if RUN_IF.search(code):
                    hits.append("runIfRequested")
                if EXIT.search(code) and not any(a in code for a in EXIT_ALLOW):
                    hits.append("exit()")
                if hits and not in_debug:
                    problems.append(f"{rel}:{no}: {', '.join(hits)} outside #if DEBUG")
                # @State initializer closures.
                if state_depth is None and STATE_INIT.search(code):
                    state_depth = code.count("{") - code.count("}")
                    continue
                if state_depth is not None:
                    if HOOK_TYPE.search(code) or RUN_IF.search(code) or "runUntil" in code or "ImageRenderer" in code:
                        problems.append(f"{rel}:{no}: test hook inside an @State initializer (runs during a view update)")
                    state_depth += code.count("{") - code.count("}")
                    if state_depth <= 0:
                        state_depth = None

if problems:
    print("check-debug-hooks: FAIL")
    for p in problems:
        print("  " + p)
    sys.exit(1)
print("check-debug-hooks: sources OK")
PY

# Binary checks on built Release products.
status=0
for target in "$@"; do
  bins=()
  if [[ -d "$target" ]]; then
    while IFS= read -r -d '' f; do
      if file -b "$f" | grep -q "Mach-O"; then bins+=("$f"); fi
    done < <(find "$target" -type f \( -perm -u+x -o -name '*.dylib' \) -print0)
  else
    bins+=("$target")
  fi
  for b in "${bins[@]}"; do
    if strings -a "$b" 2>/dev/null | grep -E -q 'FONDATION_RENDER_|FONDATION_KEYCHAIN_SELFTEST|FONDATION_WIDGETS_RENDER'; then
      echo "check-debug-hooks: FAIL $b holds a FONDATION_RENDER_* (or self-test) name"
      status=1
    fi
    if nm -a "$b" 2>/dev/null | grep -E -q 'Snapshots|Renders|runIfRequested'; then
      echo "check-debug-hooks: FAIL $b holds a Debug hook symbol"
      status=1
    fi
  done
  [[ $status -eq 0 ]] && echo "check-debug-hooks: binary OK $target"
done
exit $status
