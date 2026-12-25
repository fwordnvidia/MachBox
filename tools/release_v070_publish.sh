#!/usr/bin/env bash
# MachBox v0.7.0 multi-repo release preflight & publish helper.
# Default mode is --dry-run (strictly read-only; zero remote pushes or tags).
# Only pass --execute when you are ready to tag and push all 4 repositories.
set -euo pipefail

MODE="dry-run"
if [[ "${1:-}" == "--execute" ]]; then
  MODE="execute"
elif [[ "${1:-}" == "--dry-run" || -z "${1:-}" ]]; then
  MODE="dry-run"
else
  echo "Usage: $0 [--dry-run | --execute]" >&2
  exit 2
fi

HOST_REPO="/Volumes/2tb（游戏）/macos-on-ios-public"
BB_RUNTIME="/Volumes/2tb（游戏）/kurosaki/Developer/_research/bloodborne-native/bloodborne-runtime"
BB_CPU="/Volumes/2tb（游戏）/kurosaki/Developer/_research/bloodborne-native/bloodborne-runtime/bbcpu"
BB_RECOMP="/Volumes/2tb（游戏）/kurosaki/Developer/_research/bloodborne-native/bloodborne-recomp"
TAG="v0.7.0"
BRANCH="feat/v070-arch-overhaul"

REPOS=("$HOST_REPO" "$BB_RUNTIME" "$BB_CPU" "$BB_RECOMP")

echo "=== MachBox ${TAG} Release Helper (mode=${MODE}) ==="

VERSION_VAL="$(tr -d '[:space:]' < "$HOST_REPO/VERSION")"
if [[ "$VERSION_VAL" != "0.7.0" ]]; then
  echo "ERROR: Expected VERSION=0.7.0, got '${VERSION_VAL}'" >&2
  exit 1
fi
echo "[OK] VERSION=${VERSION_VAL}"

for r in "${REPOS[@]}"; do
  if [[ ! -d "$r/.git" && ! -f "$r/.git" ]]; then
    echo "ERROR: Repo not found: $r" >&2
    exit 1
  fi
  cur_branch="$(git -C "$r" branch --show-current)"
  cur_head="$(git -C "$r" rev-parse --short HEAD)"
  dirty="$(git -C "$r" status --porcelain --untracked-files=no)"
  if [[ -n "$dirty" ]]; then
    echo "ERROR: Tracked uncommitted changes in $r:" >&2
    echo "$dirty" >&2
    exit 1
  fi
  echo "[OK] clean: $r (branch=${cur_branch} head=${cur_head})"
done

echo "=== Running machbox_doctor.py ==="
python3 "$HOST_REPO/tools/machbox_doctor.py"

if [[ "$MODE" == "dry-run" ]]; then
  echo ""
  echo "=== DRY-RUN PREVIEW (no tags created, nothing pushed) ==="
  for r in "${REPOS[@]}"; do
    echo "# Repo: $r"
    echo "  git -C \"$r\" checkout main && git -C \"$r\" merge --no-ff ${BRANCH}"
    echo "  git -C \"$r\" tag -a ${TAG} -m \"MachBox ${TAG}\""
    echo "  git -C \"$r\" push origin main ${TAG}"
  done
  echo ""
  echo "[OK] Dry-run preflight passed. Re-run with --execute only when ready to publish."
  exit 0
fi

echo "=== EXECUTING TAG & PUSH (${TAG}) ==="
for r in "${REPOS[@]}"; do
  echo "--- Publishing $r ---"
  git -C "$r" tag -a "$TAG" -m "MachBox ${TAG}"
  git -C "$r" push origin "$BRANCH" "$TAG"
done
echo "[OK] MachBox ${TAG} tagged and pushed."
