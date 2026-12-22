#!/usr/bin/env python3
"""Host-only contract tests for TASK_20261222_05 Steam HTTP 401 self-healing & cache."""
from __future__ import annotations

import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


class Steam401ResilienceContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.store = (ROOT / "crates" / "machbox-core" / "src" / "steam" / "store.rs").read_text(encoding="utf-8")
        cls.cm = (ROOT / "crates" / "machbox-core" / "src" / "steam" / "cm.rs").read_text(encoding="utf-8")
        cls.ui = (ROOT / "container" / "steam_store_ui.m").read_text(encoding="utf-8")

    def test_auto_refresh_and_cm_fallback_present(self) -> None:
        self.assertIn("pub fn access_token_needs_refresh", self.store)
        self.assertIn("pub async fn try_refresh_web_access_token", self.store)
        self.assertIn("pub async fn refresh_access_token_via_cm", self.cm)
        self.assertIn("Authentication.GenerateAccessTokenForApp#1", self.cm)
        self.assertIn("EMSG_CLIENT_LICENSE_LIST", self.cm)
        self.assertIn("cached_license_packages", self.cm)
        self.assertIn("if web_err.is_some() && !license_synced", self.store)

    def test_per_account_cache_legacy_fallback_and_dynamic_version(self) -> None:
        self.assertIn("steam_owned_library_%@.json", self.ui)
        self.assertIn("legacyOwnedAppsCachePath", self.ui)
        self.assertIn("owned_apps_cache.json", self.ui)
        self.assertIn("CFBundleShortVersionString", self.ui)
        self.assertNotIn("v0.4.0", self.ui)


if __name__ == "__main__":
    unittest.main()
