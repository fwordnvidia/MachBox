#!/usr/bin/env python3
"""Fetch the newest MachBox task specification from the Google Drive inbox.

Default inbox:
  ~/Library/CloudStorage/GoogleDrive-*/我的云端硬盘/01_项目与宣传/MachBox/00_待执行任务书/
  (also matches 'My Drive/01_项目与宣传/MachBox/00_待执行任务书/').

Supports:
  - .md / .txt (direct UTF-8 read)
  - .gdoc (doc_id from JSON or com.google.drivefs.item-id#S xattr, exported via:
      1. `gdrive readonly export <id> <out> --format md`
      2. `rclone` (if configured)
      3. `https://docs.google.com/document/d/<id>/export?format=md`)

Writes plain markdown/text to /tmp/machbox_active_task.md and tracks completed
tasks in <repo>/.git/machbox_gd_inbox_state.json (filename, mtime, sha256).
"""

from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
import urllib.request
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

SUPPORTED_EXTS = {".md", ".txt", ".gdoc"}
INBOX_REL_CANDIDATES = (
    Path("我的云端硬盘/01_项目与宣传/MachBox/00_待执行任务书"),
    Path("My Drive/01_项目与宣传/MachBox/00_待执行任务书"),
)
DEFAULT_OUT = Path("/tmp/machbox_active_task.md")


def find_repo_root() -> Path:
    here = Path(__file__).resolve()
    for parent in (here.parent, *here.parents):
        if (parent / ".git").exists():
            return parent
    return Path.cwd()


def default_state_path(repo_root: Optional[Path] = None) -> Path:
    root = repo_root or find_repo_root()
    return root / ".git" / "machbox_gd_inbox_state.json"


def discover_inbox() -> Optional[Path]:
    env = os.environ.get("MACHBOX_GD_INBOX", "").strip()
    if env:
        p = Path(env).expanduser()
        return p if p.is_dir() else None
    cloud_root = Path.home() / "Library" / "CloudStorage"
    if not cloud_root.is_dir():
        return None
    for entry in sorted(cloud_root.glob("GoogleDrive-*")):
        for rel in INBOX_REL_CANDIDATES:
            cand = entry / rel
            if cand.is_dir():
                return cand
    return None


def list_task_files(inbox: Path) -> List[Path]:
    if not inbox.is_dir():
        return []
    files: List[Path] = []
    for p in inbox.iterdir():
        if not p.is_file():
            continue
        if p.name.startswith(".") or p.name.startswith("~$"):
            continue
        if p.suffix.lower() not in SUPPORTED_EXTS:
            continue
        files.append(p)
    # Sort newest first: (mtime_ns, name)
    files.sort(key=lambda item: (item.stat().st_mtime_ns, item.name), reverse=True)
    return files


def extract_gdoc_id(path: Path) -> Optional[str]:
    # 1. Try JSON body (.gdoc stub written by Google Drive Desktop)
    try:
        raw = path.read_text(encoding="utf-8", errors="replace").strip()
        if raw.startswith("{"):
            data = json.loads(raw)
            for key in ("doc_id", "resource_id", "id"):
                val = data.get(key)
                if isinstance(val, str) and val.strip():
                    return val.strip()
            url = data.get("url", "")
            if isinstance(url, str) and "/document/d/" in url:
                return url.split("/document/d/", 1)[1].split("/", 1)[0].split("?", 1)[0]
    except Exception:
        pass
    # 2. Try macOS DriveFS extended attribute
    try:
        res = subprocess.run(
            ["xattr", "-p", "com.google.drivefs.item-id#S", str(path)],
            capture_output=True,
            text=True,
            timeout=5,
        )
        if res.returncode == 0 and res.stdout.strip():
            return res.stdout.strip()
    except Exception:
        pass
    return None


def export_gdoc_bytes(path: Path, doc_id: str) -> Tuple[bytes, str]:
    errors: List[str] = []

    # Method 1: gdrive CLI (signed-in plugin shim)
    gdrive_bin = shutil.which("gdrive")
    if gdrive_bin:
        with tempfile.NamedTemporaryFile(suffix=".md", delete=False) as tf:
            tmp_out = Path(tf.name)
        try:
            res = subprocess.run(
                [gdrive_bin, "readonly", "export", doc_id, str(tmp_out), "--format", "md"],
                capture_output=True,
                text=True,
                timeout=60,
            )
            if res.returncode == 0 and tmp_out.exists() and tmp_out.stat().st_size > 0:
                return tmp_out.read_bytes(), "gdrive"
            errors.append(f"gdrive rc={res.returncode}: {(res.stderr or res.stdout).strip()[:200]}")
        except Exception as exc:
            errors.append(f"gdrive error: {exc}")
        finally:
            try:
                tmp_out.unlink(missing_ok=True)
            except Exception:
                pass

    # Method 2: rclone (if installed and remote configured)
    rclone_bin = shutil.which("rclone")
    if rclone_bin:
        remote = os.environ.get("MACHBOX_RCLONE_REMOTE", "").strip()
        if not remote:
            try:
                remotes = subprocess.run(
                    [rclone_bin, "listremotes"], capture_output=True, text=True, timeout=5
                )
                for line in remotes.stdout.splitlines():
                    line = line.strip()
                    if line:
                        remote = line
                        break
            except Exception:
                remote = ""
        if remote:
            try:
                rel = f"{remote}01_项目与宣传/MachBox/00_待执行任务书/{path.stem}.md"
                res = subprocess.run(
                    [rclone_bin, "cat", "--drive-export-formats", "md", rel],
                    capture_output=True,
                    timeout=60,
                )
                if res.returncode == 0 and res.stdout:
                    return res.stdout, f"rclone({remote})"
                errors.append(f"rclone rc={res.returncode}: {res.stderr.decode('utf-8', 'replace')[:200]}")
            except Exception as exc:
                errors.append(f"rclone error: {exc}")

    # Method 3: Direct Docs export URL (works for link-shared docs)
    url = f"https://docs.google.com/document/d/{doc_id}/export?format=md"
    try:
        req = urllib.request.Request(url, headers={"User-Agent": "machbox-gd-inbox/1.0"})
        with urllib.request.urlopen(req, timeout=30) as resp:
            data = resp.read()
            ctype = resp.headers.get("Content-Type", "")
            if resp.status == 200 and data and "text/html" not in ctype.lower():
                return data, "https-export"
            errors.append(f"https-export status={resp.status} ctype={ctype}")
    except Exception as exc:
        errors.append(f"https-export error: {exc}")

    raise RuntimeError(
        f"Failed to export .gdoc {path.name} (doc_id={doc_id}): " + "; ".join(errors)
    )


def read_task_content(path: Path) -> Tuple[bytes, Optional[str], str]:
    ext = path.suffix.lower()
    if ext in {".md", ".txt"}:
        return path.read_bytes(), None, "direct"
    if ext == ".gdoc":
        doc_id = extract_gdoc_id(path)
        if not doc_id:
            raise RuntimeError(f"Could not extract Google Doc ID from {path}")
        data, method = export_gdoc_bytes(path, doc_id)
        return data, doc_id, method
    raise RuntimeError(f"Unsupported task file extension: {path.suffix}")


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def load_state(state_path: Path) -> Dict[str, Any]:
    if not state_path.is_file():
        return {}
    try:
        data = json.loads(state_path.read_text(encoding="utf-8"))
        return data if isinstance(data, dict) else {}
    except Exception:
        return {}


def save_state(state_path: Path, state: Dict[str, Any]) -> None:
    state_path.parent.mkdir(parents=True, exist_ok=True)
    tmp = state_path.with_suffix(".tmp")
    tmp.write_text(json.dumps(state, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    tmp.replace(state_path)


def is_already_done(
    state: Dict[str, Any], name: str, mtime: float, content_sha: Optional[str] = None
) -> bool:
    last = state.get("last_done")
    if not isinstance(last, dict):
        return False
    if content_sha and last.get("sha256"):
        if last.get("name") == name and last.get("sha256") == content_sha:
            return True
    # Fallback metadata check (used by --peek before content download)
    if (
        content_sha is None
        and last.get("name") == name
        and abs(float(last.get("mtime", -1.0)) - mtime) < 1e-3
    ):
        return True
    # Also check completed history list by sha256
    if content_sha:
        for item in state.get("history", []):
            if isinstance(item, dict) and item.get("name") == name and item.get("sha256") == content_sha:
                return True
    return False


def now_iso() -> str:
    return dt.datetime.now(dt.timezone.utc).astimezone().isoformat(timespec="seconds")


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description="Fetch latest MachBox task from Google Drive inbox.")
    p.add_argument("--inbox", type=Path, default=None, help="Override inbox directory path.")
    p.add_argument("--out", type=Path, default=DEFAULT_OUT, help="Output markdown path.")
    p.add_argument("--state", type=Path, default=None, help="Override state JSON path.")
    p.add_argument("--peek", action="store_true", help="Inspect latest task without downloading.")
    p.add_argument("--dry-run", action="store_true", help="Fetch and preview status without updating state.")
    p.add_argument("--mark-done", action="store_true", help="Mark the active/latest task as completed.")
    p.add_argument("--force", action="store_true", help="Fetch even if already marked done.")
    return p


def main(argv: Optional[List[str]] = None) -> int:
    args = build_parser().parse_args(argv)
    inbox = args.inbox.expanduser() if args.inbox else discover_inbox()
    state_path = args.state.expanduser() if args.state else default_state_path()
    state = load_state(state_path)

    if args.mark_done:
        active = state.get("active")
        record: Optional[Dict[str, Any]] = dict(active) if isinstance(active, dict) else None
        if record is None:
            if not inbox or not inbox.is_dir():
                print("ERROR: no active task in state and inbox not found", file=sys.stderr)
                return 1
            files = list_task_files(inbox)
            if not files:
                print(f"ERROR: no task files in {inbox}", file=sys.stderr)
                return 1
            latest = files[0]
            st = latest.stat()
            content_sha = ""
            doc_id = extract_gdoc_id(latest) if latest.suffix.lower() == ".gdoc" else None
            if args.out.is_file():
                content_sha = sha256_bytes(args.out.read_bytes())
            elif latest.suffix.lower() in {".md", ".txt"}:
                content_sha = sha256_bytes(latest.read_bytes())
            record = {
                "name": latest.name,
                "path": str(latest),
                "mtime": st.st_mtime,
                "size": st.st_size,
                "doc_id": doc_id,
                "sha256": content_sha,
            }
        record["marked_done_at"] = now_iso()
        state["last_done"] = record
        history = state.get("history")
        if not isinstance(history, list):
            history = []
        if not any(
            isinstance(h, dict) and h.get("name") == record.get("name") and h.get("sha256") == record.get("sha256")
            for h in history
        ):
            history.append(record)
        state["history"] = history[-50:]
        state.pop("active", None)
        save_state(state_path, state)
        print(f"MARKED_DONE name={record['name']} sha256={str(record.get('sha256', ''))[:16]} state={state_path}")
        return 0

    if not inbox or not inbox.is_dir():
        print(f"ERROR: Google Drive inbox not found (tried {INBOX_REL_CANDIDATES})", file=sys.stderr)
        return 1

    files = list_task_files(inbox)
    if not files:
        print(f"EMPTY: no task files (.md/.txt/.gdoc) in {inbox}")
        return 2

    latest = files[0]
    st = latest.stat()
    doc_id_hint = extract_gdoc_id(latest) if latest.suffix.lower() == ".gdoc" else None
    meta_done = is_already_done(state, latest.name, st.st_mtime, None)

    if args.peek:
        status = "DONE" if meta_done else "NEW"
        print(
            f"PEEK status={status} name={latest.name} ext={latest.suffix} "
            f"mtime={st.st_mtime:.3f} size={st.st_size} doc_id={doc_id_hint or '-'}"
        )
        return 0

    data, doc_id, method = read_task_content(latest)
    digest = sha256_bytes(data)
    done = is_already_done(state, latest.name, st.st_mtime, digest)

    if args.dry_run:
        args.out.parent.mkdir(parents=True, exist_ok=True)
        args.out.write_bytes(data)
        status = "ALREADY_DONE" if done else "NEW"
        print(
            f"DRY_RUN status={status} name={latest.name} method={method} "
            f"doc_id={doc_id or '-'} bytes={len(data)} sha256={digest[:16]} out={args.out}"
        )
        return 0

    if done and not args.force:
        print(
            f"UP_TO_DATE name={latest.name} sha256={digest[:16]} "
            f"(already completed; pass --force to re-fetch)"
        )
        return 2

    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_bytes(data)
    state["active"] = {
        "name": latest.name,
        "path": str(latest),
        "mtime": st.st_mtime,
        "size": st.st_size,
        "doc_id": doc_id,
        "method": method,
        "bytes": len(data),
        "sha256": digest,
        "fetched_at": now_iso(),
        "out": str(args.out),
    }
    save_state(state_path, state)
    print(
        f"FETCHED name={latest.name} method={method} doc_id={doc_id or '-'} "
        f"bytes={len(data)} sha256={digest[:16]} out={args.out}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
