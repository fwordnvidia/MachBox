#!/usr/bin/env bash
# Zero-data-loss iPhone Air migration script for switching from kurosaki (KJQFM9Q4R2)
# to the dedicated second Personal Team (HKB7798C37, Schwarz Kopfel).
#
# Safety guarantees:
#   - Backs up old com.kurosaki.macprobe saves/configs BEFORE building or installing anything.
#   - Uses Free Personal Team entitlements (main: increased-memory-limit ONLY; helper: NO_IML=1).
#   - Re-signs COPIES of libBloodborneEngine.dylib + librecomp_s3_slim.dylib into a separate
#     iphone_team_b_runners/ folder using the SAME HKB7798C37 certificate so iPad's
#     KJQFM9Q4R2-signed runners are NEVER touched and dlopen() passes AMFI Team ID checks.
#   - Keeps old com.kurosaki.macprobe installed until explicitly invoked with --cleanup-old.
set -euo pipefail

CLEANUP_OLD=0
if [[ "${1:-}" == "--cleanup-old" ]]; then
  CLEANUP_OLD=1
fi

UDID="${IPHONE_UDID:-00008150-000A3C960178401C}"
OLD_BUNDLE="com.kurosaki.macprobe"
TEAM_B="${TEAM_B:-HKB7798C37}"
TEAM_B_LOWER="$(echo "$TEAM_B" | tr '[:upper:]' '[:lower:]')"
NEW_BUNDLE="${NEW_BUNDLE:-com.kurosaki.macprobe.${TEAM_B_LOWER}}"
NEW_HELPER="${NEW_BUNDLE}.jithelper"
REPO="/Volumes/2tb（游戏）/macos-on-ios-public"
ENGINE_SRC="${ENGINE_SRC:-/Volumes/2tb（游戏）/kurosaki/tmp_v070/eng_out_overnight_final/libBloodborneEngine.dylib}"
RECOMP_SRC="${RECOMP_SRC:-/Volumes/2tb（游戏）/kurosaki/tmp_v070/recomp_build/librecomp_s3_slim.dylib}"
STAGE_DIR="/Volumes/2tb（游戏）/kurosaki/tmp_v070/iphone_team_b_runners"
OUT_APP="/tmp/MacContainer_v070_iphone_${TEAM_B_LOWER}.app"
XCODEGEN_BIN="/Volumes/2tb（游戏）/kurosaki/.local/xcodegen-pkg/xcodegen/bin"
export PATH="$XCODEGEN_BIN:$PATH"

if [[ "$CLEANUP_OLD" -eq 1 ]]; then
  echo "=== [CLEANUP] Uninstalling old $OLD_BUNDLE from iPhone Air ($UDID) ==="
  xcrun devicectl device uninstall app --device "$UDID" --timeout 60 "$OLD_BUNDLE"
  echo "DONE: old $OLD_BUNDLE removed; $NEW_BUNDLE remains active on Team $TEAM_B."
  exit 0
fi

TS="$(date +%Y%m%d_%H%M%S)"
BACKUP_DIR="/Volumes/2tb（游戏）/kurosaki/tmp_v070/iphone_migration_backup_${TS}"
mkdir -p "$BACKUP_DIR" "$STAGE_DIR"

echo "=== [1/5] Verifying iPhone Air ($UDID) online & backing up old $OLD_BUNDLE saves ==="
xcrun devicectl device info lockState --device "$UDID" --timeout 15

backup_item() {
  local src="$1"
  local dst="$2"
  xcrun devicectl device copy from --device "$UDID" --timeout 120 \
    --domain-type appDataContainer --domain-identifier "$OLD_BUNDLE" \
    --source "$src" --destination "$dst" >/dev/null 2>&1 || return 1
}

backup_item "Documents/Games/Bloodborne/user/savedata" "$BACKUP_DIR/savedata" && echo "  OK: savedata" || echo "  WARN: savedata not found"
backup_item "Documents/Games/Bloodborne/machbox_bb_profile.json" "$BACKUP_DIR/machbox_bb_profile.json" && echo "  OK: machbox_bb_profile.json" || echo "  WARN: machbox_bb_profile.json not found"
backup_item "Documents/Games/Bloodborne/bbport.ini" "$BACKUP_DIR/bbport.ini" && echo "  OK: bbport.ini" || echo "  WARN: bbport.ini not found"
backup_item "Documents/SaveVault" "$BACKUP_DIR/SaveVault" && echo "  OK: SaveVault" || echo "  WARN: SaveVault not found"

if [[ ! -d "$BACKUP_DIR/savedata" && ! -f "$BACKUP_DIR/machbox_bb_profile.json" ]]; then
  echo "ERROR: Old app backup appears empty ($BACKUP_DIR). Aborting before touching device!" >&2
  exit 1
fi
echo "Backup verified at $BACKUP_DIR"

echo "=== [2/5] Refreshing Free Personal Team ($TEAM_B) profiles for $NEW_BUNDLE ==="
T_PROF="/tmp/machbox_iphone_profiles_${TEAM_B}"
mkdir -p "$T_PROF"
T="$T_PROF" UDID="$UDID" TEAM="$TEAM_B" PLATFORM=ios bash "$REPO/tools/make_profile.sh" "$NEW_BUNDLE" \
  com.apple.developer.kernel.increased-memory-limit
T="$T_PROF" UDID="$UDID" TEAM="$TEAM_B" PLATFORM=ios NO_IML=1 bash "$REPO/tools/make_profile.sh" "$NEW_HELPER"
MAIN_PROF="$T_PROF/profiles/${TEAM_B}_${UDID}_${NEW_BUNDLE}.mobileprovision"
HELPER_PROF="$T_PROF/profiles/${TEAM_B}_${UDID}_${NEW_HELPER}.mobileprovision"

echo "=== [3/5] Resolving exact 40-hex SHA-1 & CN for Team $TEAM_B ==="
read -r TEAM_B_SHA1 TEAM_B_CN < <(python3 - "$TEAM_B" <<'PY'
import re, subprocess, sys
team = sys.argv[1]
ident_out = subprocess.check_output(["security", "find-identity", "-v", "-p", "codesigning"], text=True)
sha1s = re.findall(r"\b([0-9A-F]{40})\b", ident_out)
pem_out = subprocess.check_output(["security", "find-certificate", "-a", "-Z", "-p"], text=True)
blocks = re.split(r"(?=SHA-1 hash: )", pem_out)
for blk in blocks:
    m_sha = re.search(r"SHA-1 hash:\s*([0-9A-F]{40})", blk)
    m_pem = re.search(r"(-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----)", blk, re.S)
    if not m_sha or not m_pem or m_sha.group(1) not in sha1s:
        continue
    subj = subprocess.check_output(["openssl", "x509", "-noout", "-subject"], input=m_pem.group(1), text=True)
    if f"OU={team}" in subj or f"OU = {team}" in subj:
        m_cn = re.search(r"CN\s*=\s*([^,\n/]+)", subj)
        cn_full = m_cn.group(1).strip() if m_cn else m_sha.group(1)
        m_id = re.search(r"\(([A-Z0-9]{10})\)", cn_full)
        print(m_sha.group(1), m_id.group(1) if m_id else cn_full)
        sys.exit(0)
sys.exit(1)
PY
)
echo "Resolved Team $TEAM_B -> sha1=$TEAM_B_SHA1 presign_id=$TEAM_B_CN"

echo "=== [4/5] Building & installing $OUT_APP ($NEW_BUNDLE) + re-signing runner copies ==="
rm -rf "$OUT_APP"
python3 "$REPO/tools/build_container.py" \
  --iphone \
  --profile "$MAIN_PROF" \
  --jit-helper-profile "$HELPER_PROF" \
  --madeira-prebuilt "$REPO/build/madeira-prebuilt" \
  --identity "$TEAM_B_SHA1" \
  --team "$TEAM_B" \
  "$OUT_APP" \
  "$NEW_BUNDLE"
codesign --verify --deep --strict "$OUT_APP"
xcrun devicectl device install app --device "$UDID" --timeout 120 "$OUT_APP"

cp -f "$ENGINE_SRC" "$STAGE_DIR/libBloodborneEngine.dylib"
cp -f "$RECOMP_SRC" "$STAGE_DIR/librecomp.dylib"
IDENTITY="$TEAM_B_CN" TEAM="$TEAM_B" APPID="${TEAM_B}.${NEW_BUNDLE}" \
  bash "$REPO/tools/presign_bb_runner.sh" "$STAGE_DIR/libBloodborneEngine.dylib" "$STAGE_DIR/librecomp.dylib"

xcrun devicectl device copy to --device "$UDID" --timeout 120 \
  --domain-type appDataContainer --domain-identifier "$NEW_BUNDLE" \
  --source "$STAGE_DIR/libBloodborneEngine.dylib" \
  --destination "Documents/Runners/Bloodborne/libBloodborneEngine.dylib.machbox-new"
xcrun devicectl device copy to --device "$UDID" --timeout 180 \
  --domain-type appDataContainer --domain-identifier "$NEW_BUNDLE" \
  --source "$STAGE_DIR/librecomp.dylib" \
  --destination "Documents/Runners/Bloodborne/librecomp.dylib.machbox-new"

echo "=== [5/5] Restoring backed-up saves & 30 FPS priority profile ==="
if [[ -d "$BACKUP_DIR/savedata" ]]; then
  xcrun devicectl device copy to --device "$UDID" --timeout 120 \
    --domain-type appDataContainer --domain-identifier "$NEW_BUNDLE" \
    --source "$BACKUP_DIR/savedata" \
    --destination "Documents/Games/Bloodborne/user/savedata"
fi
if [[ -d "$BACKUP_DIR/SaveVault" ]]; then
  xcrun devicectl device copy to --device "$UDID" --timeout 120 \
    --domain-type appDataContainer --domain-identifier "$NEW_BUNDLE" \
    --source "$BACKUP_DIR/SaveVault" \
    --destination "Documents/SaveVault"
fi
python3 "/Volumes/2tb（游戏）/kurosaki/tmp_v070/push_profile.py" "$UDID" '{
  "preset": "low_1080",
  "render_width": 800,
  "render_height": 450,
  "output_width": 1920,
  "output_height": 1080,
  "cpu_mode": "pure_static",
  "fps_limit": 30,
  "touch_controls": 1,
  "auto_hide_vpad": 1,
  "metalfx_fi": 0,
  "model_lod": 0,
  "low_physics": 1,
  "show_fps_bar": 1,
  "effects_mask": 800
}' "$NEW_BUNDLE" || true

cat <<EOF

====================================================================
MIGRATION INSTALLED (OLD $OLD_BUNDLE PRESERVED!)
1. On iPhone Air: Settings -> General -> VPN & Device Management
   -> Trust developer profile for Team $TEAM_B (Schwarz Kopfel).
2. Open new MachBox ($NEW_BUNDLE) and verify Bloodborne saves & 30 FPS.
   (Also copy CUSA03173/game data if not yet shared/imported.)
3. Once verified, optionally free old KJQFM9Q4R2 slot:
   bash "$REPO/tools/migrate_iphone_new_team.sh" --cleanup-old
4. Weekly wireless auto-resign via machbox_auto_resign.py will then
   keep $NEW_BUNDLE renewed automatically on Team $TEAM_B.
====================================================================
EOF
