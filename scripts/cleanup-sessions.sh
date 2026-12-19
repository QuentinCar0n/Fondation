#!/usr/bin/env bash
# Tidies what agent sessions leave behind. Dry run by default; --apply deletes.
#   1. Local branches already merged into the integration branch (default feat/bots),
#      except main, master, the integration branch and branches checked out anywhere.
#   2. Worktrees whose branch is merged and whose tree is clean (git worktree remove).
#   3. /tmp/claude-<uid>/* session folders untouched for 24 h with no process holding a file.
#
#   scripts/cleanup-sessions.sh [--apply] [--base <branch>]
set -euo pipefail
cd "$(dirname "$0")/.."
apply=0
base=feat/bots
while [ $# -gt 0 ]; do
  case "$1" in
    --apply) apply=1 ;;
    --base) base=$2; shift ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
  shift
done
run() { if [ "$apply" = 1 ]; then "$@"; else echo "would run: $*"; fi; }

main_tree=$(git worktree list --porcelain | awk '/^worktree /{ print substr($0, 10); exit }')

echo "== worktrees merged into $base"
git worktree list --porcelain | awk '/^worktree /{ w = substr($0, 10) } /^branch /{ print w "\t" substr($2, 12) }' |
  while IFS=$'\t' read -r tree branch; do
    [ "$tree" = "$main_tree" ] && continue
    [ "$branch" = "$base" ] && continue
    git merge-base --is-ancestor "$branch" "$base" 2>/dev/null || continue
    if [ -n "$(git -C "$tree" status --porcelain)" ]; then echo "keep $tree (uncommitted changes)"; continue; fi
    run git worktree remove "$tree"
  done

echo "== branches merged into $base"
checked_out=$(git worktree list --porcelain | awk '/^branch /{ print substr($2, 12) }')
git for-each-ref --format='%(refname:short)' refs/heads | while read -r b; do
  case "$b" in main|master|"$base") continue ;; esac
  printf '%s\n' "$checked_out" | grep -qx "$b" && { [ "$apply" = 1 ] || echo "keep $b (checked out)"; continue; }
  git merge-base --is-ancestor "$b" "$base" && run git branch -d "$b"
done

echo "== stale agent temp folders"
tmp_root="/private/tmp/claude-$(id -u)"
[ -d "$tmp_root" ] || exit 0
find "$tmp_root" -mindepth 2 -maxdepth 2 -type d | while read -r d; do
  # Anything written in the last 24 h keeps the folder. If find itself fails, keep it too:
  # a failed check must never read as "stale".
  recent=$(find "$d" -mmin -1440 -print -quit 2>/dev/null) || { echo "keep $d (cannot check)"; continue; }
  [ -n "$recent" ] && continue
  # A live session or process naming the folder (or its session id) keeps it.
  if pgrep -f -- "$d" >/dev/null || pgrep -f -- "$(basename "$d")" >/dev/null; then
    echo "keep $d (in use)"; continue
  fi
  run rm -rf "$d"
done
