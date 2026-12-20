# AGENTS.md — macos-on-ios

Run native arm64 macOS apps/games unmodified on iPad/iPhone via retagging + UIKit-backed shims.
Read README.md first; per-game notes in games/<game>/README.md.

## Rules
- No game files, saves, profiles, certificates or build outputs in git (.gitignore covers them).
- Game installs are read-only; the converter copies.
- Nothing that bypasses DRM, anti-tamper, license or store-client checks belongs in this repo; reject
  contributions that add such workarounds, decrypted binaries, keys, or code copied from Apple or games.
- Verify on the device (console, crash stack, screenshot, HUD) before calling anything fixed.
- New macOS-only API: implement in shim/overrides/<Library>.m (generated stubs log what's missing).
- Game-specific behaviour starts behind a convert_app.py option; generalize it once a second game needs it.

## Loop
`games/<game>/run.sh [secs]` -> read `$T/<bundle-id>.console.log` (SHIM/STATS lines); crash stack is
printed automatically; game logs live in the app container (copy out with devicectl).

## Google Drive Task Inbox（「看网盘新文档」）
- When asked 「看网盘新文档」 / 「看gd新文档」 / 「跑网盘最新任务书」, immediately run:
  `python3 tools/machbox_gd_inbox.py`
  to pull the newest task doc from Google Drive `01_项目与宣传/MachBox/00_待执行任务书/` into `/tmp/machbox_active_task.md` (state tracked in `.git/machbox_gd_inbox_state.json`; supports `--peek`, `--dry-run`, `--mark-done`, `--force`).
- Read `/tmp/machbox_active_task.md` and execute end-to-end without stopping unnecessarily.
- On completion, write the handover archive to **both** `/Volumes/1tb/kurosaki/MachBox_研发落盘交接档案/` and Google Drive `01_项目与宣传/MachBox/00_研发落盘交接档案/` (exclude pairing files and `>25 MB` binaries from Google Drive), then run `python3 tools/machbox_gd_inbox.py --mark-done`.
