#!/usr/bin/env python3
"""MachBox v0.5.0 CP2 host-only contract tests: Steam owned-library refresh.

Pins the source-level invariants of the stale-while-revalidate owned library:
  * GetOwnedGames passes skip_unvetted_apps=0 + include_free_sub=1 (+ appinfo/free games),
  * the live CM ClientLicenseList -> PICS package -> AppID union is merged with WebAPI,
  * PICS common.type keeps Game/Application, keeps VR with a `[VR] ` tag, drops 228980,
    Proton/runtime packages and pure DLC/Music,
  * the UI paints the cache first, always refreshes in the background, exposes an explicit
    refresh button + pull-to-refresh + retry status bar (force_refresh = true), shows the
    required warning when falling back to cache, and rescans the lobby after installs.
"""
from __future__ import annotations

import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
STORE_UI = ROOT / "container" / "steam_store_ui.m"
MAIN = ROOT / "container" / "main.m"
CORE_H = ROOT / "container" / "include" / "machbox_core.h"
RUST_STORE = ROOT / "crates" / "machbox-core" / "src" / "steam" / "store.rs"
RUST_CM = ROOT / "crates" / "machbox-core" / "src" / "steam" / "cm.rs"
RUST_MANIFEST = ROOT / "crates" / "machbox-core" / "src" / "steam" / "manifest.rs"
RUST_PROTO = ROOT / "crates" / "machbox-core" / "src" / "steam" / "proto.rs"
RUST_FFI = ROOT / "crates" / "machbox-core" / "src" / "ffi.rs"
RUST_TEST = ROOT / "crates" / "machbox-core" / "tests" / "v050_steam_library_tests.rs"


def read(path: Path) -> str:
    return path.read_text(encoding="utf-8")


class SteamLibraryRefreshTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ui = read(STORE_UI)
        cls.main = read(MAIN)
        cls.core_h = read(CORE_H)
        cls.store = read(RUST_STORE)
        cls.cm = read(RUST_CM)
        cls.manifest = read(RUST_MANIFEST)
        cls.proto = read(RUST_PROTO)
        cls.ffi = read(RUST_FFI)
        cls.rust_test = read(RUST_TEST)

    # ① GetOwnedGames query flags: new/unvetted and free-sub license games must not be hidden.
    def test_get_owned_games_query_flags(self) -> None:
        self.assertIn("skip_unvetted_apps=0", self.store)
        self.assertIn("include_free_sub=1", self.store)
        self.assertIn("include_played_free_games=1", self.store)
        self.assertIn("include_appinfo=1", self.store)
        # force_refresh must change the request (cache-buster) and be threaded through FFI.
        self.assertIn("if force_refresh {", self.store)
        self.assertIn("machbox_steam_list_owned_apps_json(\n    session_json: *const c_char,\n    force_refresh: u32,\n)", self.ffi)
        self.assertIn("machbox_steam_list_owned_apps_json(const char *session_json, unsigned int force_refresh)", self.core_h)
        self.assertIn("machbox_steam_list_owned_apps_json(sessJSON.UTF8String, force ? 1u : 0u)", self.ui)
        self.assertIn("store::list_owned_steam_apps_complete(", self.ffi)
        self.assertIn('assert!(url.contains("skip_unvetted_apps=0")', self.rust_test)

    # ② CM ClientLicenseList -> PICS package -> AppID union.
    def test_cm_license_package_union(self) -> None:
        self.assertIn("EMSG_CLIENT_LICENSE_LIST: u32 = 780", self.proto)
        self.assertIn("encode_client_license_list_req", self.proto)
        self.assertIn("decode_client_license_list_resp", self.proto)
        self.assertIn("encode_pics_packages_req", self.proto)
        self.assertIn("decode_pics_package_info_vdf", self.proto)
        self.assertIn("parse_pics_package_appids_vdf", self.manifest)
        self.assertIn("parse_pics_package_appids_vdf(&vdf)", self.cm)
        self.assertIn("fetch_owned_package_ids", self.cm)
        self.assertIn("fetch_package_appids", self.cm)
        self.assertIn("fetch_app_meta_batch", self.cm)
        self.assertIn("pub async fn fetch_license_union", self.cm)
        # Fresh license list + package mapping on every refresh (no stale first-login cache).
        self.assertNotIn("LICENSE_CACHE", self.cm)
        self.assertIn("fetch_license_union(session, &web_ids)", self.store)
        self.assertIn("merge_owned_library(web, &license_ids, &meta)", self.store)
        self.assertIn("license_synced", self.ffi)
        self.assertIn("updated_session", self.ffi)
        self.assertIn("updated_session", self.ui)

    # ③ PICS common.type + VR keep filter, 228980 / pure DLC / Music dropped.
    def test_pics_type_vr_filter_and_tags(self) -> None:
        self.assertIn("pub app_type: String", self.manifest)
        self.assertIn("pub is_vr: bool", self.manifest)
        self.assertIn('find_key_ci(m, "type")', self.manifest)
        for flag in ("openvrsupport", "vrhmd_only", "vrhmd", "openxr", "openvr"):
            self.assertIn(flag, self.manifest)
        self.assertIn("pub fn should_skip_owned_app", self.store)
        self.assertIn("if app_id == 228980", self.store)
        self.assertIn('if t == "dlc" || t == "music"', self.store)
        self.assertIn('low.starts_with("proton")', self.store)
        self.assertIn("pub fn tag_vr_name", self.store)
        self.assertIn('format!("[VR] {raw_name}")', self.store)
        # The Rust unit test pins Game/Application/VR kept and 228980/Proton/DLC/Music excluded.
        self.assertIn('assert!(!should_skip_owned_app(2106840, "PARANORMASIGHT", "Game"));', self.rust_test)
        self.assertIn('assert!(!should_skip_owned_app(993090, "Lossless Scaling", "Application"));', self.rust_test)
        self.assertIn('assert!(should_skip_owned_app(228980, "Steamworks Common Redistributables", ""));', self.rust_test)
        self.assertIn('assert!(should_skip_owned_app(555, "Some DLC", "DLC"));', self.rust_test)
        self.assertIn('assert_eq!(tag_vr_name("Half-Life: Alyx", true), "[VR] Half-Life: Alyx");', self.rust_test)
        self.assertIn("assert_eq!(ids, vec![3000002, 3000001, 993090, 2106840]);", self.rust_test)

    # ④ UI stale-while-revalidate + refresh button / pull-to-refresh / failure banner.
    def test_stale_while_revalidate_and_refresh_controls(self) -> None:
        ui = self.ui
        # Cache is painted first, remote fetch always follows in the background.
        self.assertIn("- (void)loadOwnedAppsFromCacheIfEmpty", ui)
        self.assertIn("if (!force) {\n        [self loadOwnedAppsFromCacheIfEmpty];\n    }", ui)
        self.assertIn("Stale-While-Revalidate", ui)
        self.assertIn("machbox_steam_list_owned_apps_json(sessJSON.UTF8String, force ? 1u : 0u)", ui)
        # Explicit refresh button + pull-to-refresh both pass force_refresh = true.
        self.assertIn('MCLoc(@"🔄 刷新", @"🔄 Refresh")', ui)
        self.assertIn("@selector(refreshOwnedTapped)", ui)
        self.assertIn("- (void)refreshOwnedTapped { [self fetchOwnedAppsForce:YES]; }", ui)
        self.assertIn("UIRefreshControl", ui)
        self.assertIn("@selector(ownedRefreshPulled:)", ui)
        self.assertIn("- (void)ownedRefreshPulled:(UIRefreshControl *)rc", ui)
        self.assertIn("[self fetchOwnedAppsForce:YES];", ui)
        # Failure banner text (cache fallback) and tap-to-retry.
        self.assertIn("⚠️ 同步最新 Steam 库失败（当前显示本地缓存），点击重试", ui)
        self.assertIn("@selector(retryOwnedSyncTapped)", ui)
        self.assertIn("- (void)retryOwnedSyncTapped { [self fetchOwnedAppsForce:YES]; }", ui)
        # Atomic cache update + smooth reload; new appids cue the lobby rescan.
        self.assertIn("[d writeToFile:[self ownedAppsCachePath] atomically:YES];", ui)
        self.assertIn("ss.allOwnedApps = newItems;", ui)
        self.assertIn("[ss saveOwnedAppsToCache:ss.allOwnedApps];", ui)
        self.assertIn("[ss.resultsTable reloadData];", ui)
        self.assertIn("if (changed) ss.libraryDirty = YES;", ui)

    # ⑤ Filter capsules + count summary.
    def test_filter_capsules_and_count_summary(self) -> None:
        ui = self.ui
        self.assertIn('MCLoc(@"全部", @"All")', ui)
        self.assertIn('MCLoc(@"游戏", @"Games")', ui)
        self.assertIn('MCLoc(@"工具与VR", @"Tools & VR")', ui)
        self.assertIn("- (void)ownedFilterChanged:(UISegmentedControl *)seg", ui)
        self.assertIn("if (filter == 1 && toolVr) continue;", ui)
        self.assertIn("if (filter == 2 && !toolVr) continue;", ui)
        self.assertIn("- (BOOL)ownedItemIsToolOrVR:", ui)
        self.assertIn('MCLoc(@"共 %lu 款（含 %lu 款工具/VR）", @"%lu games (%lu tools/VR)")', ui)

    # ⑥ Lobby rescan on panel close and after install completion.
    def test_lobby_rescan_callbacks(self) -> None:
        ui = self.ui
        self.assertIn("if (self.libraryDirty) {\n        self.libraryDirty = NO;\n        if (self.onLibraryUpdated) self.onLibraryUpdated();\n    }", ui)
        self.assertIn("if (ss.onLibraryUpdated) ss.onLibraryUpdated();", ui)
        self.assertIn("vc.onLibraryUpdated = ^{\n        [weakSelf reloadLibrary];\n    };", self.main)
        self.assertIn("- (void)reloadLibrary", self.main)
        # Install completion marks the cache clean and triggers the lobby rescan.
        self.assertIn("ss.libraryDirty = NO;\n            if (ss.onLibraryUpdated) ss.onLibraryUpdated();", ui)


if __name__ == "__main__":
    unittest.main(verbosity=2)
