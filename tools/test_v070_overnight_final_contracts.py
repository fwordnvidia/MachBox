"""Offline contract tests for MachBox v0.7.0 overnight final run (Stages 1-5)."""

import os
import unittest

REPO_ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
RT_ROOT = "/Volumes/2tb（游戏）/kurosaki/Developer/_research/bloodborne-native/bloodborne-runtime"
RECOMP_ROOT = "/Volumes/2tb（游戏）/kurosaki/Developer/_research/bloodborne-native/bloodborne-recomp"


def _read(path: str) -> str:
    with open(path, "r", encoding="utf-8", errors="replace") as f:
        return f.read()


class TestV070OvernightFinalContracts(unittest.TestCase):
    def test_release_draft_and_roadmap_exist(self):
        notes = os.path.join(REPO_ROOT, "docs", "RELEASE_NOTES_v0.7.0_DRAFT.md")
        roadmap = os.path.join(REPO_ROOT, "docs", "ROADMAP_v0.7_v0.8.md")
        self.assertTrue(os.path.isfile(notes))
        self.assertTrue(os.path.isfile(roadmap))
        notes_txt = _read(notes)
        self.assertIn("DRAFT", notes_txt)
        self.assertIn("313,615,008", notes_txt)
        self.assertIn("No `git tag` and no `git push`", notes_txt)

    def test_v080_rust_modules_exported(self):
        lib_rs = _read(os.path.join(REPO_ROOT, "crates", "machbox-core", "src", "lib.rs"))
        self.assertIn("pub mod offline_port_advisor;", lib_rs)
        self.assertIn("pub mod shader_cache_bundle;", lib_rs)
        advisor = _read(os.path.join(REPO_ROOT, "crates", "machbox-core", "src", "offline_port_advisor.rs"))
        self.assertIn("UnsupportedDrmPresent", advisor)
        self.assertIn("Do not attempt bypass", advisor)
        bundle = _read(os.path.join(REPO_ROOT, "crates", "machbox-core", "src", "shader_cache_bundle.rs"))
        self.assertIn('b"MBSC\\x01\\x00\\x00\\x00"', bundle)
        self.assertIn("ChecksumMismatch", bundle)

    def test_stage2_and_stage4_engine_contracts(self):
        if not os.path.isdir(RT_ROOT):
            self.skipTest("bloodborne-runtime sibling repo not present")
        arch_h = _read(os.path.join(RT_ROOT, "gpu", "shadps4", "video_core", "renderer_metal", "mtl_archive_policy.h"))
        self.assertIn("kBatchWriteThreshold", arch_h)
        pool_h = _read(os.path.join(RT_ROOT, "gpu", "shadps4", "video_core", "renderer_vulkan", "vk_staging_pool_policy.h"))
        self.assertIn("kLazyPrewarmBlocks = 2", pool_h)
        self.assertIn("kLazyIdleFrames = 600", pool_h)
        pool_cpp = _read(os.path.join(RT_ROOT, "gpu", "shadps4", "video_core", "renderer_vulkan", "vk_staging_buffer_pool.cpp"))
        self.assertIn("BB_WC_POOL", pool_cpp)
        self.assertIn("SelectTrimIndices", pool_cpp)
        bridge_m = _read(os.path.join(RT_ROOT, "ios", "machbox_bridge", "bb_machbox_bridge.m"))
        self.assertIn("BB_METAL_ARCHIVE", bridge_m)
        self.assertIn("BB_FREE_SPIRV_AFTER_PSO", bridge_m)

    def test_stage3_recomp_dead_strip_contract(self):
        if not os.path.isdir(RECOMP_ROOT):
            self.skipTest("bloodborne-recomp sibling repo not present")
        build_py = _read(os.path.join(RECOMP_ROOT, "tools", "recomp", "build_library.py"))
        self.assertIn("-Wl,-dead_strip", build_py)
        self.assertIn("_bb_recomp_init", build_py)
        self.assertIn("BB_RECOMP_STRIP_LOCAL", build_py)


if __name__ == "__main__":
    unittest.main()
