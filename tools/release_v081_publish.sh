#!/usr/bin/env bash
# MachBox v0.8.1 multi-repo release preflight & publish helper.
# Default mode is --dry-run (strictly read-only; zero git tags or remote pushes).
# Only pass --execute when you are ready to tag locally and push fwordnvidia/MachBox.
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

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEFAULT_HOST_REPO="$(cd "${SCRIPT_DIR}/.." && pwd)"

HOST_REPO="${MACHBOX_HOST_REPO:-$DEFAULT_HOST_REPO}"
BB_RUNTIME="${MACHBOX_BB_RUNTIME:-/Volumes/2tb（游戏）/kurosaki/Developer/_research/bloodborne-native/bloodborne-runtime}"
BB_CPU="${MACHBOX_BB_CPU:-/Volumes/2tb（游戏）/kurosaki/Developer/_research/bloodborne-native/bloodborne-runtime/bbcpu}"
BB_RECOMP="${MACHBOX_BB_RECOMP:-/Volumes/2tb（游戏）/kurosaki/Developer/_research/bloodborne-native/bloodborne-recomp}"
EXPECTED_VERSION="0.8.1"
TAG="v${EXPECTED_VERSION}"

REPOS=("$HOST_REPO" "$BB_RUNTIME" "$BB_CPU" "$BB_RECOMP")

echo "=== MachBox ${TAG} Release Helper (mode=${MODE}) ==="

python3 - "$HOST_REPO" "$EXPECTED_VERSION" <<'PY'
import json
import os
import re
import sys

repo_root, expected = sys.argv[1], sys.argv[2]
errors = []

ver_file = os.path.join(repo_root, "VERSION")
if not os.path.isfile(ver_file):
    errors.append("missing VERSION")
else:
    with open(ver_file, encoding="utf-8") as f:
        got = f.read().strip()
    if got != expected:
        errors.append(f"VERSION={got!r} (expected {expected!r})")

for rel in ("desktop/package.json", "desktop/src-tauri/tauri.conf.json"):
    p = os.path.join(repo_root, rel)
    if not os.path.isfile(p):
        errors.append(f"missing {rel}")
        continue
    with open(p, encoding="utf-8") as f:
        data = json.load(f)
    got = data.get("version")
    if got != expected:
        errors.append(f"{rel} version={got!r} (expected {expected!r})")

for rel in ("crates/machbox-core/Cargo.toml", "crates/machbox-wg-relay/Cargo.toml", "desktop/src-tauri/Cargo.toml"):
    p = os.path.join(repo_root, rel)
    if not os.path.isfile(p):
        errors.append(f"missing {rel}")
        continue
    with open(p, encoding="utf-8") as f:
        txt = f.read()
    m = re.search(r'(?m)^version\s*=\s*"([^"]+)"', txt)
    got = m.group(1) if m else None
    if got != expected:
        errors.append(f"{rel} version={got!r} (expected {expected!r})")

rn_file = os.path.join(repo_root, "docs", f"RELEASE_NOTES_v{expected}.md")
if not os.path.isfile(rn_file) or os.path.getsize(rn_file) == 0:
    errors.append(f"missing or empty docs/RELEASE_NOTES_v{expected}.md")

if errors:
    for err in errors:
        print(f"ERROR: {err}", file=sys.stderr)
    sys.exit(1)

print(f"[OK] All version files aligned to {expected} and docs/RELEASE_NOTES_v{expected}.md is non-empty")
PY

for r in "${REPOS[@]}"; do
  if [[ ! -d "$r/.git" && ! -f "$r/.git" ]]; then
    echo "ERROR: Repo not found: $r" >&2
    exit 1
  fi
  cur_branch="$(git -C "$r" branch --show-current)"
  if [[ -z "$cur_branch" ]]; then
    echo "ERROR: Detached HEAD in $r; checkout a named branch before releasing" >&2
    exit 1
  fi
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
DOCTOR_ARGS=(--json)
if [[ -n "${MACHBOX_APP_PATH:-}" ]]; then
  DOCTOR_ARGS+=(--app "$MACHBOX_APP_PATH")
fi
DOCTOR_JSON="$(python3 "$HOST_REPO/tools/machbox_doctor.py" "${DOCTOR_ARGS[@]}")"
python3 - "$DOCTOR_JSON" <<'PY'
import json
import sys

report = json.loads(sys.argv[1])
s = report.get("summary", {})
ok = s.get("ok", 0)
warn = s.get("warn", 0)
fail = s.get("fail", 0)
print(f"=== MachBox Doctor Summary (OK={ok} WARN={warn} FAIL={fail}) ===")
for c in report.get("checks", []):
    if c.get("status") != "OK":
        print(f"[{c.get('status')}] {c.get('id')}: {c.get('detail')}", file=sys.stderr)
if warn != 0 or fail != 0:
    print(f"ERROR: machbox_doctor.py requires WARN=0 FAIL=0 (got WARN={warn} FAIL={fail})", file=sys.stderr)
    sys.exit(1)
PY

is_fwordnvidia_origin() {
  local repo="$1"
  local url
  url="$(git -C "$repo" config --get remote.origin.url 2>/dev/null || true)"
  [[ "$url" =~ github\.com[:/]fwordnvidia/ ]]
}

if [[ "$MODE" == "dry-run" ]]; then
  echo ""
  echo "=== DRY-RUN PREVIEW (no tags created, nothing pushed) ==="
  for r in "${REPOS[@]}"; do
    cur_branch="$(git -C "$r" branch --show-current)"
    origin_url="$(git -C "$r" config --get remote.origin.url 2>/dev/null || true)"
    echo "# Repo: $r (branch=${cur_branch})"
    if [[ "$cur_branch" != "main" ]]; then
      echo "  git -C \"$r\" checkout main && git -C \"$r\" merge --no-ff \"${cur_branch}\""
    fi
    echo "  git -C \"$r\" tag -a \"${TAG}\" -m \"MachBox ${TAG}\""
    if is_fwordnvidia_origin "$r"; then
      echo "  git -C \"$r\" push origin main \"${TAG}\""
    else
      echo "  [SKIP-PUSH] non-fwordnvidia or missing origin (${origin_url:-<none>}), tagged ${TAG} locally only"
    fi
  done
  echo ""
  echo "[OK] Dry-run preflight passed. Re-run with --execute only when ready to publish."
  exit 0
fi

echo "=== EXECUTING TAG & PUSH (${TAG}) ==="
for r in "${REPOS[@]}"; do
  cur_branch="$(git -C "$r" branch --show-current)"
  origin_url="$(git -C "$r" config --get remote.origin.url 2>/dev/null || true)"
  echo "--- Publishing $r (branch=${cur_branch}) ---"
  if [[ "$cur_branch" != "main" ]]; then
    git -C "$r" checkout main && git -C "$r" merge --no-ff --no-edit "$cur_branch"
  fi
  git -C "$r" tag -a "$TAG" -m "MachBox ${TAG}"
  if is_fwordnvidia_origin "$r"; then
    git -C "$r" push origin main "$TAG"
  else
    echo "[SKIP-PUSH] non-fwordnvidia or missing origin (${origin_url:-<none>}), tagged ${TAG} locally only"
  fi
done
echo "[OK] MachBox ${TAG} tagged and pushed."
