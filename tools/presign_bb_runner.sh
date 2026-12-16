#!/usr/bin/env bash
# Pre-signs external Mach-O .dylib runners on Mac using MachBox's selfsign.c (tools/mc_sign_mac.c)
# so iOS AMFI validates application-identifier + team-identifier (XML+DER) without restricted entitlements
# and without triggering an on-device ~600 MiB self-signing OOM spike on librecomp.dylib (~294 MiB).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
IDENTITY="${IDENTITY:-CS3NWAM8AX}"
TEAM="${TEAM:-KJQFM9Q4R2}"
APPID="${APPID:-${TEAM}.com.kurosaki.macprobe}"
SIGN_BIN="/tmp/mc_sign_mac"

if [[ $# -lt 1 ]]; then
    echo "Usage: $0 <dylib_path> [<dylib_path> ...]" >&2
    exit 2
fi

if [[ ! -x "$SIGN_BIN" || "$ROOT/container/selfsign.c" -nt "$SIGN_BIN" || "$ROOT/tools/mc_sign_mac.c" -nt "$SIGN_BIN" ]]; then
    clang -O2 -I"$ROOT/container" "$ROOT/container/selfsign.c" "$ROOT/tools/mc_sign_mac.c" \
        -framework Security -framework CoreFoundation -o "$SIGN_BIN"
fi

TMP_FILES=()
cleanup_tmps() {
    for tf in "${TMP_FILES[@]:-}"; do
        [[ -n "$tf" && -e "$tf" ]] && rm -f "$tf"
    done
}
trap cleanup_tmps EXIT

for target in "$@"; do
    if [[ ! -f "$target" ]]; then
        echo "Missing file: $target" >&2
        exit 1
    fi
    tmp_target="${target}.presign.$$.tmp"
    TMP_FILES+=("$tmp_target")
    cp -p "$target" "$tmp_target"
    "$SIGN_BIN" "$tmp_target" "$IDENTITY" "$TEAM" "$APPID"
    codesign -vvv "$tmp_target"
    mv -f "$tmp_target" "$target"
done
