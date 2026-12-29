#!/usr/bin/env python3
"""Release readiness tests for MachBox v0.8.0 (Track D)."""

from __future__ import annotations

import json
import os
import re
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
EXPECTED_VERSION = "0.8.0"


def _read_cargo_package_version(path: Path) -> str | None:
    text = path.read_text(encoding="utf-8")
    in_package = False
    for line in text.splitlines():
        stripped = line.strip()
        if stripped.startswith("["):
            in_package = stripped == "[package]"
            continue
        if in_package:
            m = re.match(r'^version\s*=\s*"([^"]+)"', stripped)
            if m:
                return m.group(1)
    return None


def _init_git_repo(repo_dir: Path, files: dict[str, str], branch: str = "feat/v080-bb-perf") -> None:
    repo_dir.mkdir(parents=True, exist_ok=True)
    for rel, content in files.items():
        fp = repo_dir / rel
        fp.parent.mkdir(parents=True, exist_ok=True)
        fp.write_text(content, encoding="utf-8")
    subprocess.run(["git", "init", "-b", branch], cwd=repo_dir, check=True, capture_output=True)
    subprocess.run(["git", "config", "user.name", "MachBox Test"], cwd=repo_dir, check=True, capture_output=True)
    subprocess.run(["git", "config", "user.email", "test@machbox.local"], cwd=repo_dir, check=True, capture_output=True)
    subprocess.run(["git", "add", "."], cwd=repo_dir, check=True, capture_output=True)
    subprocess.run(["git", "commit", "-m", "init"], cwd=repo_dir, check=True, capture_output=True)


class TestV080ReleaseReadiness(unittest.TestCase):
    def test_all_version_manifests_aligned_to_080(self) -> None:
        cur_ver = (ROOT / "VERSION").read_text(encoding="utf-8").strip()
        self.assertIn(cur_ver, (EXPECTED_VERSION, "0.8.1"))
        for rel in ("desktop/package.json", "desktop/src-tauri/tauri.conf.json"):
            data = json.loads((ROOT / rel).read_text(encoding="utf-8"))
            self.assertEqual(data.get("version"), cur_ver, f"{rel} version mismatch")
        for rel in ("crates/machbox-core/Cargo.toml", "desktop/src-tauri/Cargo.toml"):
            self.assertEqual(
                _read_cargo_package_version(ROOT / rel),
                cur_ver,
                f"{rel} package version mismatch",
            )

    def test_release_notes_v080_exists_and_covers_core_pillars(self) -> None:
        rn = ROOT / "docs" / "RELEASE_NOTES_v0.8.0.md"
        self.assertTrue(rn.is_file(), "missing docs/RELEASE_NOTES_v0.8.0.md")
        text = rn.read_text(encoding="utf-8")
        self.assertGreater(len(text), 800)
        for token in (
            "v0.8.0",
            "NoteReuse",
            "StreamUploadDedupCache",
            "AMD CAS",
            "149,152",
            "librecomp.dylib",
            ".mbsc",
            "DXMT_ASYNC_READBACK_OPT",
            "4 MiB",
            "Dr0..Dr7",
            "vaddps",
            "mythic",
            "SaveVault",
            "engine_inspector",
            "Love2D",
            "Godot 4.6.3",
            "FNA",
            "machbox_doctor.py",
        ):
            self.assertIn(token, text, f"release notes missing {token!r}")

    def test_desktop_new_commands_registered_and_mit_isolated(self) -> None:
        lib_rs = (ROOT / "desktop" / "src-tauri" / "src" / "lib.rs").read_text(encoding="utf-8")
        app_js = (ROOT / "desktop" / "ui" / "app.js").read_text(encoding="utf-8")
        m = re.search(r"tauri::generate_handler!\s*\[([\s\S]*?)\]", lib_rs)
        self.assertIsNotNone(m)
        handler_body = m.group(1)
        for cmd in ("inspect_ondevice_l1l2_eligibility", "inspect_shader_warmup_bundle"):
            self.assertIn(cmd, handler_body, f"{cmd} missing from generate_handler![]")
            self.assertRegex(app_js, rf'invoke\s*\(\s*"{cmd}"', f"{cmd} not invoked in desktop/ui/app.js")

        forbidden = re.compile(r"upstream/madeira|libMadeiraEngine|steam_bridge|madeira-dock|\bcontainer/")
        for fp in (ROOT / "desktop").rglob("*"):
            if not fp.is_file() or fp.suffix not in (".rs", ".toml", ".js", ".html", ".json", ".css"):
                continue
            if any(part in ("target", "node_modules", ".git") for part in fp.parts):
                continue
            txt = fp.read_text(encoding="utf-8", errors="replace")
            self.assertIsNone(forbidden.search(txt), f"MIT isolation violation in {fp}")

    def test_release_script_flags_and_dry_run_never_tags_or_pushes(self) -> None:
        script = ROOT / "tools" / "release_v080_publish.sh"
        self.assertTrue(script.is_file())
        self.assertTrue(bool(script.stat().st_mode & stat.S_IXUSR), "release_v080_publish.sh must be executable")
        syn = subprocess.run(["bash", "-n", str(script)], capture_output=True, text=True)
        self.assertEqual(syn.returncode, 0, syn.stderr)

        bad_arg = subprocess.run(["bash", str(script), "--bogus"], capture_output=True, text=True)
        self.assertEqual(bad_arg.returncode, 2)

        with tempfile.TemporaryDirectory(prefix="mb_rel080_test_") as tmp:
            troot = Path(tmp)
            host = troot / "host"
            rt = troot / "runtime"
            cpu = troot / "bbcpu"
            recomp = troot / "recomp"
            stub_doctor = (
                "import json\n"
                "print(json.dumps({'summary': {'ok': 23, 'warn': 0, 'fail': 0}, 'checks': []}))\n"
            )
            _init_git_repo(
                host,
                {
                    "VERSION": "0.8.0\n",
                    "desktop/package.json": json.dumps({"version": "0.8.0"}),
                    "desktop/src-tauri/tauri.conf.json": json.dumps({"version": "0.8.0"}),
                    "crates/machbox-core/Cargo.toml": '[package]\nname = "machbox-core"\nversion = "0.8.0"\n',
                    "desktop/src-tauri/Cargo.toml": '[package]\nname = "maccontainer_desktop"\nversion = "0.8.0"\n',
                    "docs/RELEASE_NOTES_v0.8.0.md": "# MachBox v0.8.0\n",
                    "tools/machbox_doctor.py": stub_doctor,
                },
            )
            for sub in (rt, cpu, recomp):
                _init_git_repo(sub, {"README.md": "ok\n"})

            env = os.environ.copy()
            env.update(
                {
                    "MACHBOX_HOST_REPO": str(host),
                    "MACHBOX_BB_RUNTIME": str(rt),
                    "MACHBOX_BB_CPU": str(cpu),
                    "MACHBOX_BB_RECOMP": str(recomp),
                }
            )
            for args in ([], ["--dry-run"]):
                proc = subprocess.run(["bash", str(script), *args], env=env, capture_output=True, text=True)
                self.assertEqual(proc.returncode, 0, proc.stderr + proc.stdout)
                self.assertIn("DRY-RUN PREVIEW", proc.stdout)
                for sub in (host, rt, cpu, recomp):
                    tags = subprocess.run(["git", "-C", str(sub), "tag", "-l"], capture_output=True, text=True, check=True)
                    self.assertEqual(tags.stdout.strip(), "", f"dry-run unexpectedly created tag in {sub}")

            # Mismatched Cargo version must fail preflight
            (host / "crates" / "machbox-core" / "Cargo.toml").write_text(
                '[package]\nname = "machbox-core"\nversion = "0.7.0"\n', encoding="utf-8"
            )
            subprocess.run(["git", "commit", "-am", "drift"], cwd=host, check=True, capture_output=True)
            fail_proc = subprocess.run(["bash", str(script)], env=env, capture_output=True, text=True)
            self.assertNotEqual(fail_proc.returncode, 0)
            self.assertIn("crates/machbox-core/Cargo.toml", fail_proc.stderr)

    def test_release_script_mixed_branch_topology_dry_run(self) -> None:
        script = ROOT / "tools" / "release_v080_publish.sh"
        with tempfile.TemporaryDirectory(prefix="mb_rel080_mixed_") as tmp:
            troot = Path(tmp)
            host = troot / "host"
            rt = troot / "runtime"
            cpu = troot / "bbcpu"
            recomp = troot / "recomp"
            stub_doctor = (
                "import json\n"
                "print(json.dumps({'summary': {'ok': 23, 'warn': 0, 'fail': 0}, 'checks': []}))\n"
            )
            _init_git_repo(
                host,
                {
                    "VERSION": "0.8.0\n",
                    "desktop/package.json": json.dumps({"version": "0.8.0"}),
                    "desktop/src-tauri/tauri.conf.json": json.dumps({"version": "0.8.0"}),
                    "crates/machbox-core/Cargo.toml": '[package]\nname = "machbox-core"\nversion = "0.8.0"\n',
                    "desktop/src-tauri/Cargo.toml": '[package]\nname = "maccontainer_desktop"\nversion = "0.8.0"\n',
                    "docs/RELEASE_NOTES_v0.8.0.md": "# MachBox v0.8.0\n",
                    "tools/machbox_doctor.py": stub_doctor,
                },
                branch="feat/v080-bb-perf",
            )
            for sub in (rt, cpu, recomp):
                _init_git_repo(sub, {"README.md": "ok\n"}, branch="main")

            subprocess.run(
                ["git", "-C", str(host), "remote", "add", "origin", "https://github.com/fwordnvidia/MachBox.git"],
                check=True,
                capture_output=True,
            )
            subprocess.run(
                ["git", "-C", str(rt), "remote", "add", "origin", "https://github.com/bloodborne-native/bloodborne-runtime.git"],
                check=True,
                capture_output=True,
            )

            env = os.environ.copy()
            env.update(
                {
                    "MACHBOX_HOST_REPO": str(host),
                    "MACHBOX_BB_RUNTIME": str(rt),
                    "MACHBOX_BB_CPU": str(cpu),
                    "MACHBOX_BB_RECOMP": str(recomp),
                }
            )
            proc = subprocess.run(["bash", str(script), "--dry-run"], env=env, capture_output=True, text=True)
            self.assertEqual(proc.returncode, 0, proc.stderr + proc.stdout)

            # Parse preview sections keyed by repo path
            preview = proc.stdout.split("=== DRY-RUN PREVIEW", 1)[1]
            sections: dict[str, str] = {}
            cur_key: str | None = None
            buf: list[str] = []
            for line in preview.splitlines():
                m = re.match(r"^# Repo: (.+?) \(branch=", line)
                if m:
                    if cur_key is not None:
                        sections[cur_key] = "\n".join(buf)
                    cur_key = m.group(1)
                    buf = [line]
                elif cur_key is not None:
                    if not line.strip():
                        sections[cur_key] = "\n".join(buf)
                        cur_key = None
                        buf = []
                    else:
                        buf.append(line)
            if cur_key is not None:
                sections[cur_key] = "\n".join(buf)

            self.assertIn(str(host), sections)
            self.assertIn('checkout main && git -C', sections[str(host)])
            self.assertIn('merge --no-ff "feat/v080-bb-perf"', sections[str(host)])
            self.assertIn('tag -a "v0.8.0" -m "MachBox v0.8.0"', sections[str(host)])
            self.assertIn('push origin main "v0.8.0"', sections[str(host)])
            self.assertNotIn("[SKIP-PUSH]", sections[str(host)])

            for sub in (rt, cpu, recomp):
                sec = sections[str(sub)]
                self.assertNotIn("checkout main", sec, f"main repo {sub} must not preview checkout main")
                self.assertNotIn("merge --no-ff", sec, f"main repo {sub} must not preview merge")
                self.assertIn('tag -a "v0.8.0" -m "MachBox v0.8.0"', sec)
                self.assertNotIn('push origin main "v0.8.0"', sec)
                self.assertIn("[SKIP-PUSH]", sec)

            for sub in (host, rt, cpu, recomp):
                tags = subprocess.run(["git", "-C", str(sub), "tag", "-l"], capture_output=True, text=True, check=True)
                self.assertEqual(tags.stdout.strip(), "", f"dry-run unexpectedly created tag in {sub}")

    def test_release_script_execute_remote_ownership_guard(self) -> None:
        script = ROOT / "tools" / "release_v080_publish.sh"
        with tempfile.TemporaryDirectory(prefix="mb_rel080_exec_") as tmp:
            troot = Path(tmp)
            host_bare = troot / "host_origin.git"
            host = troot / "host"
            rt = troot / "runtime"
            cpu = troot / "bbcpu"
            recomp = troot / "recomp"
            stub_doctor = (
                "import json\n"
                "print(json.dumps({'summary': {'ok': 23, 'warn': 0, 'fail': 0}, 'checks': []}))\n"
            )

            subprocess.run(["git", "init", "--bare", "-b", "main", str(host_bare)], check=True, capture_output=True)

            _init_git_repo(
                host,
                {
                    "VERSION": "0.8.0\n",
                    "desktop/package.json": json.dumps({"version": "0.8.0"}),
                    "desktop/src-tauri/tauri.conf.json": json.dumps({"version": "0.8.0"}),
                    "crates/machbox-core/Cargo.toml": '[package]\nname = "machbox-core"\nversion = "0.8.0"\n',
                    "desktop/src-tauri/Cargo.toml": '[package]\nname = "maccontainer_desktop"\nversion = "0.8.0"\n',
                    "docs/RELEASE_NOTES_v0.8.0.md": "# MachBox v0.8.0\n",
                    "tools/machbox_doctor.py": stub_doctor,
                },
                branch="main",
            )
            subprocess.run(
                ["git", "-C", str(host), "remote", "add", "origin", "https://github.com/fwordnvidia/MachBox.git"],
                check=True,
                capture_output=True,
            )
            subprocess.run(
                ["git", "-C", str(host), "config", "--local", f"url.{host_bare}.insteadOf", "https://github.com/fwordnvidia/MachBox.git"],
                check=True,
                capture_output=True,
            )
            subprocess.run(["git", "-C", str(host), "push", "-u", "origin", "main"], check=True, capture_output=True)
            subprocess.run(["git", "-C", str(host), "checkout", "-b", "feat/v080-bb-perf"], check=True, capture_output=True)
            (host / "CHANGELOG.md").write_text("## [0.8.0]\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(host), "add", "CHANGELOG.md"], check=True, capture_output=True)
            subprocess.run(["git", "-C", str(host), "commit", "-m", "v0.8.0 work"], check=True, capture_output=True)

            _init_git_repo(rt, {"README.md": "rt\n"}, branch="main")
            subprocess.run(
                ["git", "-C", str(rt), "remote", "add", "origin", "https://github.com/bloodborne-native/bloodborne-runtime.git"],
                check=True,
                capture_output=True,
            )
            subprocess.run(["git", "-C", str(rt), "checkout", "-b", "feat/v080-bb-perf"], check=True, capture_output=True)
            (rt / "perf.txt").write_text("tuned\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(rt), "add", "perf.txt"], check=True, capture_output=True)
            subprocess.run(["git", "-C", str(rt), "commit", "-m", "bb perf"], check=True, capture_output=True)

            _init_git_repo(cpu, {"README.md": "cpu\n"}, branch="main")

            _init_git_repo(recomp, {"README.md": "recomp\n"}, branch="main")
            subprocess.run(
                ["git", "-C", str(recomp), "remote", "add", "origin", "https://github.com/bloodborne-native/bloodborne-recomp.git"],
                check=True,
                capture_output=True,
            )

            env = os.environ.copy()
            env.update(
                {
                    "MACHBOX_HOST_REPO": str(host),
                    "MACHBOX_BB_RUNTIME": str(rt),
                    "MACHBOX_BB_CPU": str(cpu),
                    "MACHBOX_BB_RECOMP": str(recomp),
                }
            )
            proc = subprocess.run(["bash", str(script), "--execute"], env=env, capture_output=True, text=True)
            self.assertEqual(proc.returncode, 0, proc.stderr + proc.stdout)

            for repo in (host, rt, cpu, recomp):
                br = subprocess.run(["git", "-C", str(repo), "branch", "--show-current"], capture_output=True, text=True, check=True)
                self.assertEqual(br.stdout.strip(), "main", f"{repo} should be on main")
                tag = subprocess.run(["git", "-C", str(repo), "tag", "-l", "v0.8.0"], capture_output=True, text=True, check=True)
                self.assertEqual(tag.stdout.strip(), "v0.8.0", f"{repo} missing local tag v0.8.0")

            remote_head = subprocess.run(
                ["git", "-C", str(host_bare), "rev-parse", "refs/heads/main"], capture_output=True, text=True, check=True
            ).stdout.strip()
            local_head = subprocess.run(
                ["git", "-C", str(host), "rev-parse", "HEAD"], capture_output=True, text=True, check=True
            ).stdout.strip()
            self.assertEqual(remote_head, local_head)
            remote_tag = subprocess.run(
                ["git", "-C", str(host_bare), "rev-parse", "refs/tags/v0.8.0^{}"], capture_output=True, text=True, check=True
            ).stdout.strip()
            self.assertEqual(remote_tag, local_head)

            self.assertEqual(proc.stdout.count("[SKIP-PUSH]"), 3, proc.stdout)
            self.assertIn("https://github.com/bloodborne-native/bloodborne-runtime.git", proc.stdout)
            self.assertIn("<none>", proc.stdout)
            self.assertIn("https://github.com/bloodborne-native/bloodborne-recomp.git", proc.stdout)


if __name__ == "__main__":
    unittest.main()
