#!/usr/bin/env python3
"""
Fast cross-project conversation scanner for daily unfinished-task reminders.
Uses Lmemory session excerpts first (~400x smaller than raw logs), then does
targeted tail-only raw JSONL reads for truncated, newer, or unsynced sessions.
"""

from __future__ import annotations

import argparse
import fcntl
import hashlib
import json
import math
import os
import plistlib
import re
import shlex
import stat
import subprocess
import sys
import tempfile
import time
from collections import defaultdict
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Any

SHANGHAI_TZ = timezone(timedelta(hours=8))


def resolve_default_vault() -> Path:
    """Resolve the user's Lmemory/Obsidian vault without hardcoding a personal path."""
    for env_key in ("LMEMORY_VAULT", "OBSIDIAN_VAULT"):
        val = os.environ.get(env_key, "").strip()
        if val:
            p = Path(val).expanduser()
            if p.exists():
                return p
    plist_path = Path.home() / "Library/LaunchAgents/local.dsh-lmemory.daily-evolution.plist"
    if plist_path.is_file():
        try:
            with plist_path.open("rb") as fh:
                plist_data = plistlib.load(fh)
            env_vars = plist_data.get("EnvironmentVariables") or {}
            v = str(env_vars.get("OBSIDIAN_VAULT", "")).strip()
            if v:
                p = Path(v).expanduser()
                if p.exists():
                    return p
        except Exception:
            pass
    return Path.home() / "Documents/LmemoryVault"


DEFAULT_VAULT = resolve_default_vault()
DEFAULT_EXCERPTS_DIR = DEFAULT_VAULT / "05 时间日志/会话摘录"
DEFAULT_CODEX_DIR = Path.home() / ".codex/sessions"
DEFAULT_AGY_DIR = Path.home() / ".gemini/antigravity/brain"
DEFAULT_CURSOR_DIR = Path.home() / ".cursor/projects"
DEFAULT_CLAUDE_DIR = Path.home() / ".claude/projects"
DEFAULT_STATE_FILE = Path(__file__).resolve().parent / "state.json"
LMEMORY_PYTHON = Path.home() / ".local/share/uv/tools/lmemory/bin/python"

NOISE_PROJECTS = {"x-ai-blogger", "daily-todo-reminder", "TodoNotch"}
NOISE_RE = re.compile(
    r"(?:^(?:Only the tools attached to this request|Context handoff|"
    r"t3_code_orchestration_instructions|Act as the research sub-agent|"
    r"Act as the review sub-agent|Delegated task node|纠正候选|纠正[｜：:]|"
    r"<heartbeat>|请严格按以下(?:闭环|防限流)|请作为 Boloop|"
    r"请执行每日\s*9\s*点跨项目待办扫描|<t3_code_orchestration_instructions)|"
    r"\[TodoNotch-Completion-Check\]|"
    r"Only the tools attached to this request|sent this message, not the user\.|"
    r"Act as the (?:implementation|research|review) sub-agent)",
    re.I,
)
AUTOMATION_MARKER_RE = re.compile(r"\[ZEROGROK|<paseo-system", re.I)
SYSTEM_MSG_RE = re.compile(
    r"^(?:# AGENTS\.md|<environment_context|<permissions instructions|"
    r"<collaboration_mode|<turn_aborted|<send_user_message_question_reply|"
    r"<system-reminder|<user_instructions|<task-notification)",
    re.I,
)
TURN_ASK_RE = re.compile(r"^-\s*\*\*(?:问|Q)\*\*[^：:]*[：:]\s*(.*)$")
TURN_ANS_RE = re.compile(r"^\s*\*\*(?:答|A)\*\*[：:]\s*(.*)$")
PROJECT_PATH_RE = re.compile(r"/Users/[^/\s]+/projects/([^/\s)'\"`]+)")

POLL_NOISE_RE = re.compile(r"\[TodoNotch-Completion-Check\]|\[ZEROGROK|<paseo-system|lmemory-llm-[\w-]+|var-folders-[\w-]*-agb-live-[\w-]*", re.I)
UNKNOWN_PROJECTS = {"", "-", "unknown", "测试", "综合"}

HEAD_BYTES = 16 * 1024
TAIL_BYTES = 1024 * 1024
TAIL_FALLBACK_BYTES = 4 * 1024 * 1024
ASK_CLIP = 2000
ANSWER_CLIP = 2500  # Keep tail of reply where next steps / open items live


def fmt_iso(ts: float) -> str:
    return datetime.fromtimestamp(ts, tz=SHANGHAI_TZ).isoformat(timespec="seconds")


def parse_timestamp(value: str) -> float | None:
    try:
        parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
        return (parsed if parsed.tzinfo else parsed.replace(tzinfo=SHANGHAI_TZ)).timestamp()
    except ValueError:
        return None


def clip_head(text: str, limit: int = ASK_CLIP) -> str:
    s = re.sub(r"\s+", " ", (text or "").strip())
    return s if len(s) <= limit else s[:limit] + "…"


def clip_tail(text: str, limit: int = ANSWER_CLIP) -> str:
    """Keep the end of assistant replies so open questions/TODOs are never clipped."""
    s = re.sub(r"[ \t]+", " ", (text or "").strip())
    s = re.sub(r"\n{3,}", "\n\n", s)
    if len(s) <= limit:
        return s
    return "…" + s[-limit:]


def clean_user_text(raw: str) -> str:
    s = (raw or "").strip()
    for tag in ("USER_REQUEST", "user_request"):
        m = re.search(rf"<{tag}>\s*([\s\S]*?)\s*</{tag}>", s)
        if m:
            s = m.group(1).strip()
            break
    if "## My request:" in s:
        s = s.split("## My request:", 1)[1].strip()
    return s


def is_noise(title: str = "", project: str = "", ask: str = "") -> bool:
    project = (project or "").strip().lower()
    if project in NOISE_PROJECTS or project.startswith("lmemory-llm-"):
        return True
    if re.match(r"var-folders-.*-agb-live-", project):
        return True
    if AUTOMATION_MARKER_RE.search(title) or AUTOMATION_MARKER_RE.search(ask):
        return True
    # Keep the original filters on the same normalized text they saw before.
    title, ask = clip_head(title, 120), clip_head(ask)
    probe = f"{title}\n{ask}".strip()
    if not probe:
        return True
    if NOISE_RE.search(title.strip()) or NOISE_RE.search(ask.strip()):
        return True
    if SYSTEM_MSG_RE.search(probe):
        return True
    return False


def parse_frontmatter(text: str) -> tuple[dict[str, str], str]:
    normalized = text.replace("\r\n", "\n")
    if not normalized.startswith("---\n"):
        return {}, normalized
    end = normalized.find("\n---\n", 4)
    if end == -1:
        return {}, normalized
    meta: dict[str, str] = {}
    for line in normalized[4:end].splitlines():
        m = re.match(r"^([A-Za-z0-9_]+)\s*:\s*(.*)$", line)
        if m:
            val = m.group(2).strip()
            if len(val) >= 2 and val[0] == val[-1] and val[0] in ("'", '"'):
                val = val[1:-1]
            meta[m.group(1)] = val
    return meta, normalized[end + 5 :].strip()


def read_head_and_tail_lines(path: Path, tail_bytes: int = TAIL_BYTES) -> tuple[list[str], list[str], bool]:
    """Read only first HEAD_BYTES and last tail_bytes to avoid loading huge JSONL files."""
    size = path.stat().st_size
    if size <= HEAD_BYTES + tail_bytes:
        lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
        return lines, lines, False
    with path.open("rb") as fh:
        head_raw = fh.read(HEAD_BYTES)
        fh.seek(max(0, size - tail_bytes))
        tail_raw = fh.read()
    head_lines = head_raw.decode("utf-8", errors="replace").splitlines()
    tail_lines = tail_raw.decode("utf-8", errors="replace").splitlines()
    if len(tail_lines) > 1:
        tail_lines = tail_lines[1:]  # drop partial first line after seek
    return head_lines, tail_lines, True


def parse_excerpt_md(path: Path, mtime: float) -> dict[str, Any] | None:
    raw = path.read_text(encoding="utf-8", errors="replace")
    meta, body = parse_frontmatter(raw)
    if meta.get("type", "").lower() == "correction":
        return None
    agent = (meta.get("agent") or "other").strip().lower()
    session_id = (meta.get("session") or path.stem).strip()
    project = (meta.get("project") or "").strip()
    if not project or project == "-":
        pr = meta.get("project_root", "").strip()
        project = Path(pr).name if pr else "unknown"
    title = (meta.get("title") or path.stem).strip()

    turns: list[dict[str, str]] = []
    cur: dict[str, str] | None = None
    in_ans = False
    for line in body.splitlines():
        m_ask = TURN_ASK_RE.match(line)
        if m_ask:
            if cur:
                turns.append(cur)
            cur = {"ask": m_ask.group(1).strip(), "answer": ""}
            in_ans = False
            continue
        m_ans = TURN_ANS_RE.match(line)
        if m_ans and cur is not None:
            cur["answer"] = m_ans.group(1).strip()
            in_ans = True
            continue
        if cur is not None and (line.startswith("  ") or line == ""):
            key = "answer" if in_ans else "ask"
            cur[key] = (cur[key] + "\n" + line.strip()).strip()
    if cur:
        turns.append(cur)

    tail_turns = turns[-3:]
    truncated = ("超出一页的摘录上限" in body) or any(
        t["answer"].rstrip().endswith("…") for t in tail_turns
    )
    first_turn = re.search(r"(?m)^-\s*\*\*(?:问|Q)\*\*[^(\n（]*[（(](\d\d:\d\d(?::\d\d)?)[）)]", body)
    first_day = meta.get("date") or path.name[:10]
    return {
        "agent": agent,
        "session_id": session_id,
        "project": project,
        "started_at": parse_timestamp(f"{first_day}T{first_turn[1]}") if first_turn else None,
        "cwd": meta.get("project_root", ""),
        "source": "lmemory-excerpt",
        "updated_at": fmt_iso(mtime),
        "mtime": mtime,
        "title": title,
        "excerpt_path": str(path),
        "raw_path": None,
        "truncated": truncated,
        "tail_turns": [
            {"ask": t["ask"], "answer": clip_tail(t["answer"])}
            for t in tail_turns
        ],
    }


def _extract_content_text(content: Any) -> str:
    if isinstance(content, str):
        return content.strip()
    if isinstance(content, list):
        parts = []
        for item in content:
            if isinstance(item, dict) and isinstance(item.get("text"), str):
                parts.append(item["text"])
            elif isinstance(item, str):
                parts.append(item)
        return "\n".join(parts).strip()
    return ""


def _build_turns(events: list[tuple[str, str]]) -> list[dict[str, str]]:
    turns: list[dict[str, str]] = []
    for role, text in events:
        if role == "user":
            turns.append({"ask": text, "answer": ""})
        elif role == "assistant":
            if not turns:
                turns.append({"ask": "", "answer": text})
            else:
                turns[-1]["answer"] = text
    return turns[-3:]


def parse_codex_raw(path: Path, mtime: float) -> dict[str, Any] | None:
    head_lines, tail_lines, was_sliced = read_head_and_tail_lines(path)
    session_id = ""
    cwd = ""
    first_ask = ""
    started_at = None
    for line in head_lines:
        if not line.strip():
            continue
        try:
            obj = json.loads(line)
        except json.JSONDecodeError:
            continue
        if obj.get("type") == "session_meta" and isinstance(obj.get("payload"), dict):
            pl = obj["payload"]
            session_id = session_id or str(pl.get("id") or pl.get("session_id") or "")
            cwd = cwd or str(pl.get("cwd") or "")
            started_at = started_at or parse_timestamp(str(pl.get("timestamp") or obj.get("timestamp") or ""))
            src = str(pl.get("source") or "")
            origin = str(pl.get("originator") or "")
            # Skip automated headless / subagent runs
            if "exec" in origin.lower() or "subagent" in src.lower() or "thread_spawn" in src.lower():
                return None
        elif not first_ask and obj.get("type") == "response_item":
            pl = obj.get("payload") or {}
            if pl.get("type") == "message" and pl.get("role") == "user":
                txt = _extract_content_text(pl.get("content"))
                if txt and not SYSTEM_MSG_RE.search(txt):
                    first_ask = clean_user_text(txt)

    def _extract_codex_events(lines: list[str]) -> list[tuple[str, str]]:
        ev: list[tuple[str, str]] = []
        for line in lines:
            if not line.strip():
                continue
            try:
                obj = json.loads(line)
            except json.JSONDecodeError:
                continue
            typ = obj.get("type")
            pl = obj.get("payload") or {}
            if typ == "response_item" and pl.get("type") == "message":
                role = pl.get("role")
                txt = _extract_content_text(pl.get("content"))
                if not txt:
                    continue
                if role == "user":
                    if SYSTEM_MSG_RE.search(txt):
                        continue
                    cleaned = clean_user_text(txt)
                    if cleaned:
                        ev.append(("user", cleaned))
                elif role == "assistant" and pl.get("phase") != "commentary":
                    ev.append(("assistant", txt))
            elif typ == "event_msg":
                et = pl.get("type")
                if et == "user_message" and pl.get("message"):
                    cleaned = clean_user_text(str(pl["message"]))
                    if cleaned and not SYSTEM_MSG_RE.search(cleaned):
                        ev.append(("user", cleaned))
                elif et == "agent_message" and pl.get("phase") != "commentary" and pl.get("message"):
                    ev.append(("assistant", str(pl["message"]).strip()))
        return ev

    events = _extract_codex_events(tail_lines)
    if was_sliced and not any(r == "assistant" for r, _ in events):
        _, wider_tail, _ = read_head_and_tail_lines(path, TAIL_FALLBACK_BYTES)
        events = _extract_codex_events(wider_tail)

    tail_turns = _build_turns(events)
    if not tail_turns:
        return None
    title = first_ask or tail_turns[0]["ask"] or path.stem
    project = Path(cwd).name if cwd else "unknown"
    return {
        "agent": "codex",
        "session_id": session_id or path.stem,
        "project": project,
        "started_at": started_at,
        "cwd": cwd,
        "source": "raw-tail",
        "updated_at": fmt_iso(mtime),
        "mtime": mtime,
        "title": title,
        "excerpt_path": None,
        "raw_path": str(path),
        "truncated": False,
        "tail_turns": [
            {"ask": t["ask"], "answer": clip_tail(t["answer"])}
            for t in tail_turns
        ],
    }


def parse_antigravity_raw(path: Path, mtime: float) -> dict[str, Any] | None:
    session_id = path.parents[2].name
    head_lines, tail_lines, was_sliced = read_head_and_tail_lines(path)
    first_ask = ""
    started_at = None
    for line in head_lines:
        if not line.strip():
            continue
        try:
            obj = json.loads(line)
        except json.JSONDecodeError:
            continue
        if obj.get("type") == "USER_INPUT" and obj.get("content"):
            started_at = parse_timestamp(str(obj.get("timestamp") or obj.get("created_at") or ""))
            first_ask = clean_user_text(str(obj["content"]))
            if first_ask:
                break

    def _extract_agy_events(lines: list[str]) -> list[tuple[str, str]]:
        ev: list[tuple[str, str]] = []
        for line in lines:
            if not line.strip():
                continue
            try:
                obj = json.loads(line)
            except json.JSONDecodeError:
                continue
            typ = obj.get("type")
            content = obj.get("content")
            if not content:
                continue
            if typ == "USER_INPUT":
                cleaned = clean_user_text(str(content))
                if cleaned and not SYSTEM_MSG_RE.search(cleaned):
                    ev.append(("user", cleaned))
            elif typ == "PLANNER_RESPONSE":
                ev.append(("assistant", str(content).strip()))
        return ev

    events = _extract_agy_events(tail_lines)
    if was_sliced and not any(r == "assistant" for r, _ in events):
        _, wider_tail, _ = read_head_and_tail_lines(path, TAIL_FALLBACK_BYTES)
        events = _extract_agy_events(wider_tail)

    tail_turns = _build_turns(events)
    if not tail_turns:
        return None
    probe = f"{first_ask} " + " ".join(t["ask"] + " " + t["answer"] for t in tail_turns)
    m_proj = PROJECT_PATH_RE.search(probe)
    project = m_proj.group(1) if m_proj else "unknown"
    title = first_ask or tail_turns[0]["ask"] or session_id
    return {
        "agent": "antigravity",
        "session_id": session_id,
        "project": project,
        "started_at": started_at,
        "source": "raw-tail",
        "updated_at": fmt_iso(mtime),
        "mtime": mtime,
        "title": title,
        "excerpt_path": None,
        "raw_path": str(path),
        "truncated": False,
        "tail_turns": [
            {"ask": t["ask"], "answer": clip_tail(t["answer"])}
            for t in tail_turns
        ],
    }


def parse_claude_or_cursor_raw(path: Path, mtime: float, agent: str) -> dict[str, Any] | None:
    head_lines, tail_lines, _ = read_head_and_tail_lines(path)
    cwd = ""
    session_id = path.stem
    events: list[tuple[str, str]] = []
    started_at = None

    for line in head_lines[:15]:
        try:
            obj = json.loads(line)
        except json.JSONDecodeError:
            continue
        if obj.get("isSidechain") or obj.get("entrypoint") == "sdk":
            return None
        cwd = cwd or str(obj.get("cwd") or "")
        started_at = started_at or parse_timestamp(str(obj.get("timestamp") or ""))
        session_id = str(obj.get("sessionId") or session_id)

    for line in tail_lines:
        if not line.strip():
            continue
        try:
            obj = json.loads(line)
        except json.JSONDecodeError:
            continue
        role = obj.get("role") or obj.get("type")
        msg = obj.get("message") if isinstance(obj.get("message"), dict) else obj
        if role not in ("user", "assistant"):
            role = msg.get("role")
        if role not in ("user", "assistant"):
            continue
        txt = _extract_content_text(msg.get("content"))
        if not txt:
            continue
        if role == "user":
            if SYSTEM_MSG_RE.search(txt):
                continue
            cleaned = clean_user_text(txt)
            if cleaned:
                events.append(("user", cleaned))
        else:
            events.append(("assistant", txt))

    tail_turns = _build_turns(events)
    if not tail_turns:
        return None
    if cwd:
        project = Path(cwd).name
    elif agent == "cursor" and len(path.parents) >= 3:
        project = path.parents[2].name.split("-")[-1] or "unknown"
    else:
        project = "unknown"
    return {
        "agent": agent,
        "session_id": session_id,
        "project": project,
        "started_at": started_at,
        "cwd": cwd,
        "source": "raw-tail",
        "updated_at": fmt_iso(mtime),
        "mtime": mtime,
        "title": tail_turns[0]["ask"] or session_id,
        "excerpt_path": None,
        "raw_path": str(path),
        "truncated": False,
        "tail_turns": [
            {"ask": t["ask"], "answer": clip_tail(t["answer"])}
            for t in tail_turns
        ],
    }


def sync_lmemory_local(vault: Path) -> dict[str, Any]:
    """Run Lmemory's pure-local intraday session importer (0 LLM calls, ~2-4s)."""
    if not LMEMORY_PYTHON.is_file():
        return {"ran": False, "reason": "lmemory python not found"}
    env = {
        **os.environ,
        "LMEMORY_STATE_DIR": str(Path.home() / ".local/state/krouter"),
    }
    try:
        res = subprocess.run(
            [
                str(LMEMORY_PYTHON),
                "-m",
                "lmemory_router.import_sessions",
                "--vault",
                str(vault),
                "--intraday",
                "--local",
            ],
            env=env,
            capture_output=True,
            text=True,
            timeout=15,
            check=False,
        )
        return {"ran": True, "ok": res.returncode == 0, "rc": res.returncode}
    except Exception as exc:
        return {"ran": False, "reason": str(exc)}


def load_state(state_file: Path) -> dict[str, Any]:
    if not state_file.is_file():
        return {}
    try:
        return json.loads(state_file.read_text(encoding="utf-8"))
    except Exception:
        return {}


def save_state(state_file: Path, now_ts: float, summary: dict[str, Any] | None = None) -> None:
    state_file.parent.mkdir(parents=True, exist_ok=True)
    payload = {
        "initialized": True,
        "last_scan_ts": now_ts,
        "last_scan_iso": fmt_iso(now_ts),
    }
    if summary:
        payload["last_summary"] = summary
    state_file.write_text(json.dumps(payload, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")


def compute_window(state: dict[str, Any], hours_override: float | None, now_ts: float) -> tuple[float, str]:
    if hours_override is not None:
        return hours_override, f"manual_{hours_override:g}h"
    last_ts = state.get("last_scan_ts")
    if isinstance(last_ts, (int, float)) and last_ts > 0 and last_ts < now_ts:
        elapsed_h = (now_ts - last_ts) / 3600.0
        # At least 24h overlap + 1h safety buffer, capped at 7d
        return min(max(elapsed_h + 1.0, 24.0), 168.0), "incremental"
    return 168.0, "initial_7d"


CODEX_UUID_SUFFIX = re.compile(r"([0-9a-f]{8}-[0-9a-f-]{27})\.jsonl$", re.I)


def iter_codex_files(codex_dir: Path, cutoff_ts: float, now_ts: float) -> list[tuple[Path, float]]:
    if not codex_dir.is_dir():
        return []
    out: list[tuple[Path, float]] = []
    start_day = datetime.fromtimestamp(cutoff_ts, tz=SHANGHAI_TZ).date() - timedelta(days=3)
    end_day = datetime.fromtimestamp(now_ts, tz=SHANGHAI_TZ).date() + timedelta(days=1)
    d = start_day
    while d <= end_day:
        day_dir = codex_dir / f"{d.year:04d}" / f"{d.month:02d}" / f"{d.day:02d}"
        if day_dir.is_dir():
            for p in day_dir.glob("rollout-*.jsonl"):
                try:
                    mt = p.stat().st_mtime
                except FileNotFoundError:
                    continue
                if mt >= cutoff_ts:
                    out.append((p, mt))
        d += timedelta(days=1)
    return out


def file_mtime(path: Path) -> float:
    try:
        return path.stat().st_mtime
    except (FileNotFoundError, NotADirectoryError):
        return -1


def repository_at(value: str) -> Path | None:
    path = Path(value).expanduser()
    if not path.is_absolute() or not path.exists():
        return None
    path = path.resolve()
    return next(
        (ancestor for ancestor in (path, *path.parents) if (ancestor / ".git").exists()),
        None,
    )


def poll_project_roots(session: dict[str, Any], since: float, home: Path, git_cache: dict[Path, set[str]]) -> list[Path]:
    """Attribute unknown sessions using tool working paths or a named, recent Git release."""
    cwd = repository_at(session["cwd"]) if session.get("cwd") else None
    project = session["project"].casefold()
    if project not in UNKNOWN_PROJECTS:
        project_dir = home / "projects" / session["project"]
        if cwd and cwd.name.casefold() == project:
            return [cwd]
        return [project_dir.resolve()] if project_dir.name == session["project"] and (project_dir / ".git").exists() else []

    paths = [cwd] if cwd and cwd.name.casefold() not in UNKNOWN_PROJECTS else []
    raw = session["raw_path"]
    if raw:
        head, tail, sliced = read_head_and_tail_lines(Path(raw))
        for line in (head + tail if sliced else tail):
            if not any(x in line for x in ("tool_calls", "function_call", "tool_use")):
                continue
            try:
                obj = json.loads(line)
            except json.JSONDecodeError:
                continue
            if not isinstance(obj, dict):
                continue
            payload = obj.get("payload") or {}
            message = obj.get("message") or {}
            calls = obj.get("tool_calls") or []
            if payload.get("type") == "function_call":
                calls = [*calls, payload]
            if isinstance(message.get("content"), list):
                calls = [*calls, *(c for c in message["content"] if isinstance(c, dict) and c.get("type") == "tool_use")]
            for call in calls:
                if not isinstance(call, dict):
                    continue
                args = call.get("arguments") or call.get("args") or call.get("input") or {}
                if isinstance(args, str):
                    try:
                        args = json.loads(args)
                    except json.JSONDecodeError:
                        continue
                if not isinstance(args, dict):
                    continue
                for key, value in args.items():
                    if not isinstance(value, str):
                        continue
                    if key.casefold() in {"workdir", "cwd", "path", "file_path", "targetfile"}:
                        root = repository_at(value)
                        if root:
                            paths.append(root)
                    elif key.casefold() in {"cmd", "command", "commandline"}:
                        try:
                            lexer = shlex.shlex(value, posix=True, punctuation_chars=True)
                            lexer.whitespace_split = True
                            tokens = list(lexer)
                        except ValueError:
                            continue
                        width = 2 if tokens[:2] == ["git", "-C"] else 1 if tokens[:1] == ["cd"] else 0
                        if width and len(tokens) > width:
                            root = repository_at(tokens[width])
                            if root:
                                paths.append(root)

    # A repo name with its release tag is stronger than a bare path/name mention.
    blob = "\n".join([session["title"], *(t["ask"] + "\n" + t["answer"] for t in session["tail_turns"])])
    refs = re.findall(
        r"(?im)\b([A-Za-z0-9._-]+)\s+(?:release\s+)?(v\d+(?:\.\d+){1,3}(?:[-+][\w.-]+)?|\x60?[0-9a-f]{7,40}\x60?)\b", blob
    )
    for name, ref in refs:
        base = home / "projects"
        if not base.is_dir():
            break
        repo = next((p for p in base.iterdir() if p.name.casefold() == name.casefold() and (p / ".git").exists()), None)
        if not repo:
            continue
        if repo not in git_cache:
            git_cache[repo] = set()
            try:
                tags = subprocess.run(
                    ["/usr/bin/git", "-C", str(repo), "for-each-ref", "--format=%(creatordate:unix) %(refname:short)", "refs/tags"],
                    capture_output=True, text=True, timeout=2, check=True,
                ).stdout
                for line in tags.splitlines():
                    ts, _, tag = line.partition(" ")
                    if ts.isdigit() and int(ts) >= since:
                        git_cache[repo].add(tag.casefold())
                commits = subprocess.run(
                    ["/usr/bin/git", "-C", str(repo), "log", "--all", f"--since=@{int(since)}", "--format=%H", "-n", "30"],
                    capture_output=True, text=True, timeout=2, check=True,
                ).stdout
                git_cache[repo].update(commits.lower().splitlines())
            except (OSError, subprocess.SubprocessError):
                pass
        token = ref.strip("\x60").casefold()
        matches = git_cache[repo]
        if (token in matches or
                (token.startswith("v") and token[1:] in matches) or
                (not token.startswith("v") and any(commit.startswith(token) for commit in matches))):
            paths.append(repo.resolve())
    return list(dict.fromkeys(paths))


def scan_conversations(
    *,
    excerpts_dir: Path = DEFAULT_EXCERPTS_DIR,
    codex_dir: Path = DEFAULT_CODEX_DIR,
    agy_dir: Path = DEFAULT_AGY_DIR,
    cursor_dir: Path = DEFAULT_CURSOR_DIR,
    claude_dir: Path = DEFAULT_CLAUDE_DIR,
    state_file: Path = DEFAULT_STATE_FILE,
    hours_override: float | None = None,
    now_ts: float | None = None,
    do_sync: bool = False,
    vault: Path = DEFAULT_VAULT,
    since_ts: float | None = None,
    home: Path = Path.home(),
) -> dict[str, Any]:
    now_ts = now_ts if now_ts is not None else time.time()
    sync_info = sync_lmemory_local(vault) if do_sync else {"ran": False}
    poll = since_ts is not None
    if since_ts is None:
        hours, mode = compute_window(load_state(state_file), hours_override, now_ts)
        cutoff_ts = now_ts - hours * 3600.0
    else:
        cutoff_ts = since_ts
        hours, mode = max(0, now_ts - since_ts) / 3600, "poll"

    by_session: dict[tuple[str, str], dict[str, Any]] = {}
    lmemory_hits = 0
    raw_tail_backfills = 0

    # Tier 1: Lmemory session excerpts (fast, unified, already has project metadata)
    if excerpts_dir.is_dir():
        for p in (excerpts_dir.rglob("*.md") if poll else excerpts_dir.glob("*.md")):
            if not re.match(r"^\d{4}-\d{2}-\d{2}｜", p.name):
                continue
            mt = file_mtime(p)
            if mt < cutoff_ts:
                continue
            try:
                item = parse_excerpt_md(p, mt)
            except FileNotFoundError:
                continue
            if item:
                key = (item["agent"].replace("claude-code", "claude"), item["session_id"])
                prev = by_session.get(key)
                if prev is None or item["mtime"] > prev["mtime"]:
                    by_session[key] = item
                lmemory_hits += 1

    def maybe_backfill(raw_path: Path, raw_mtime: float, agent: str, session_hint: str | None, parser) -> None:
        nonlocal raw_tail_backfills
        existing = by_session.get((agent, session_hint)) if session_hint else None
        # Skip raw read if Lmemory excerpt is fresh AND untruncated
        if not poll and existing and not existing["truncated"] and raw_mtime <= existing["mtime"] + 60:
            existing["raw_path"] = str(raw_path)
            return
        try:
            parsed = parser(raw_path, raw_mtime)
        except FileNotFoundError:
            return
        if not parsed:
            return
        key = (agent, parsed["session_id"])
        if poll and agent == "antigravity":
            # The daily compatibility heuristic takes the first path mention.
            parsed["project"] = "unknown"
        existing = by_session.get(key)
        if not existing:
            by_session[key] = parsed
            raw_tail_backfills += 1
            return
        existing["raw_path"] = str(raw_path)
        if parsed.get("started_at"):
            existing["started_at"] = parsed["started_at"]
        if parsed.get("cwd"):
            existing["cwd"] = parsed["cwd"]
        if existing["project"].casefold() in UNKNOWN_PROJECTS and parsed["project"].casefold() not in UNKNOWN_PROJECTS:
            existing["project"] = parsed["project"]
        if existing["truncated"] or raw_mtime > existing["mtime"] + (0 if poll else 60):
            existing["tail_turns"] = parsed["tail_turns"]
            existing["truncated"] = False
            existing["source"] = "lmemory+raw-tail"
            if raw_mtime > existing["mtime"]:
                existing["mtime"] = raw_mtime
                existing["updated_at"] = parsed["updated_at"]
            raw_tail_backfills += 1

    # Tier 2: Targeted tail-only backfill from raw transcripts
    if agy_dir.is_dir():
        for conv_dir in agy_dir.iterdir():
            if not conv_dir.is_dir():
                continue
            logs_dir = conv_dir / ".system_generated/logs"
            full_p = logs_dir / "transcript_full.jsonl"
            std_p = logs_dir / "transcript.jsonl"
            p = max((full_p, std_p), key=file_mtime) if poll else (full_p if full_p.is_file() else std_p)
            mt = file_mtime(p)
            if mt < cutoff_ts:
                continue
            maybe_backfill(p, mt, "antigravity", conv_dir.name, parse_antigravity_raw)

    codex_prefixes: dict[str, set[str]] = defaultdict(set)
    if poll:
        codex_paths = list(codex_dir.rglob("rollout-*.jsonl"))
        archived = codex_dir.parent / "archived_sessions"
        for p in codex_paths + list(archived.glob("rollout-*.jsonl")):
            if match := CODEX_UUID_SUFFIX.search(p.name):
                sid = match[1].lower()
                codex_prefixes[sid[:8]].add(sid)
        codex_files = [(p, mt) for p in codex_paths if (mt := file_mtime(p)) >= cutoff_ts]
    else:
        codex_files = iter_codex_files(codex_dir, cutoff_ts, now_ts)
    for p, mt in codex_files:
        # Codex filename ends with -<uuid>.jsonl
        m_uuid = CODEX_UUID_SUFFIX.search(p.name)
        hint = m_uuid.group(1) if m_uuid else None
        try:
            maybe_backfill(p, mt, "codex", hint, parse_codex_raw)
        except FileNotFoundError:
            continue  # The rollout may disappear after enumeration.

    if cursor_dir.is_dir():
        for p in cursor_dir.glob("*/agent-transcripts/*/*.jsonl"):
            mt = file_mtime(p)
            if mt < cutoff_ts:
                continue
            maybe_backfill(p, mt, "cursor", p.stem, lambda fp, m: parse_claude_or_cursor_raw(fp, m, "cursor"))

    if claude_dir.is_dir():
        for p in claude_dir.glob("*/*.jsonl"):
            mt = file_mtime(p)
            if mt < cutoff_ts:
                continue
            maybe_backfill(p, mt, "claude", p.stem, lambda fp, m: parse_claude_or_cursor_raw(fp, m, "claude-code"))

    # Filter noise & sort newest first
    sessions = []
    git_cache: dict[Path, set[str]] = {}
    for s in by_session.values():
        last_ask = s["tail_turns"][-1]["ask"] if s["tail_turns"] else ""
        if not any(t["ask"] for t in s["tail_turns"]):
            continue  # Pure subagent / image-generator transcripts without user input
        if is_noise(s["title"], s["project"], last_ask):
            continue
        if poll and any(POLL_NOISE_RE.search(value or "") for value in (
            s["title"], s["project"], s.get("cwd"), s["excerpt_path"], s["raw_path"],
            *(t["ask"] + "\n" + t["answer"] for t in s["tail_turns"]),
        )):
            continue
        if poll:
            try:
                roots = poll_project_roots(s, cutoff_ts, home, git_cache)
            except FileNotFoundError:
                roots = []
            s["related_projects"] = [root.name for root in roots if not is_noise(s["title"], root.name, last_ask)]
            s["project_roots"] = [str(root) for root in roots]
            if s["project"].casefold() in UNKNOWN_PROJECTS and len(s["related_projects"]) == 1:
                s["project"] = s["related_projects"][0]
        sessions.append(s)
    sessions.sort(key=lambda x: x["mtime"], reverse=True)

    if poll:
        ambiguous = sorted(prefix for prefix, ids in codex_prefixes.items() if len(ids) > 1)
        return {"sessions": sessions, "ambiguous_codex_prefixes": ambiguous, "lmemory_sync": sync_info}

    max_shown = 120 if mode == "initial_7d" else 60
    if mode == "incremental" and hours > 30:
        max_shown = min(120, max(60, int(hours * 2)))

    shown = sessions[:max_shown]
    if len(sessions) > max_shown:
        first, second, remaining = [], [], []
        project_counts: dict[str, int] = defaultdict(int)
        for index, session in enumerate(sessions):
            project = session["project"]
            if project == "unknown" or project_counts[project] >= 2:
                remaining.append(index)
            else:
                (first if project_counts[project] == 0 else second).append(index)
                project_counts[project] += 1
        # Give each identified project a slot before assigning second slots.
        selected = (first + second + remaining)[:max_shown]
        shown = [sessions[index] for index in sorted(selected)]

    counts: dict[str, int] = defaultdict(int)
    grouped: dict[str, list[dict[str, Any]]] = defaultdict(list)
    for s in shown:
        counts[s["agent"]] += 1
        out_item = {k: v for k, v in s.items() if k not in {"mtime", "cwd", "started_at"}}
        out_item["title"] = clip_head(s["title"], 120)
        out_item["tail_turns"] = [
            {"ask": clip_head(turn["ask"]), "answer": turn["answer"]}
            for turn in s["tail_turns"]
        ]
        grouped[s["project"]].append(out_item)

    return {
        "scanned_at": fmt_iso(now_ts),
        "window_mode": mode,
        "window_hours": round(hours, 1),
        "cutoff": fmt_iso(cutoff_ts),
        "lmemory_sync": sync_info,
        "total_sessions": len(sessions),
        "shown_sessions": sum(len(v) for v in grouped.values()),
        "lmemory_hits": lmemory_hits,
        "raw_tail_backfills": raw_tail_backfills,
        "counts_by_agent": dict(counts),
        "projects": dict(grouped),
    }


def trigger_notch_app(title: str = "每日待办提醒", message: str = "") -> dict[str, Any]:
    """Ensure TodoNotch.app is running, drop a structured inbox event, and touch .trigger."""
    app_path = Path(__file__).resolve().parent / "TodoNotch.app"
    trigger_file = Path(__file__).resolve().parent / ".trigger"
    inbox_dir = Path.home() / "Library/Application Support/TodoNotch/inbox"
    if not app_path.is_dir():
        return {"ok": False, "reason": "TodoNotch.app not found"}
    running = subprocess.run(["pgrep", "-x", "TodoNotch"], capture_output=True, check=False).returncode == 0
    if not running:
        subprocess.run(["open", "-g", str(app_path)], capture_output=True, check=False)
        time.sleep(0.5)
    now_iso = fmt_iso(time.time())
    trigger_file.write_text(now_iso + "\n", encoding="utf-8")
    # Atomic drop-in event per API-LOCAL-01
    try:
        inbox_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
        ev = {
            "schema_version": "1",
            "event_id": f"antigravity:daily-todo-reminder:{now_iso}",
            "source": "antigravity",
            "task_id": "daily-todo-reminder",
            "task_name": title or "每日 9 点跨项目待办提醒",
            "status": "attention",
            "summary": message or "今日跨项目待办清单已更新",
            "artifact_path": str(DEFAULT_VAULT / "05 时间日志/每日待办.md"),
            "log_path": "",
            "occurred_at": now_iso,
        }
        tmp_f = inbox_dir / f".tmp-{int(time.time() * 1000)}.json"
        dst_f = inbox_dir / f"todo-{int(time.time() * 1000)}.json"
        tmp_f.write_text(json.dumps(ev, ensure_ascii=False) + "\n", encoding="utf-8")
        tmp_f.replace(dst_f)
    except Exception:
        pass
    return {"ok": True, "launched": not running, "trigger": str(trigger_file)}


def send_macos_notification(title: str, message: str) -> dict[str, Any]:
    notch = trigger_notch_app(title=title, message=message)
    res = subprocess.run(
        [
            "osascript",
            "-e",
            "on run argv",
            "-e",
            "display notification (item 2 of argv) with title (item 1 of argv)",
            "-e",
            "end run",
            "--",
            title,
            message,
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    return {"ok": res.returncode == 0 or notch["ok"], "notch_app": notch, "osascript_ok": res.returncode == 0, "stderr": res.stderr.strip()}


def run_self_test() -> None:
    with tempfile.TemporaryDirectory(prefix="daily-todo-scan-test-") as td:
        tmp = Path(td)
        now_ts = datetime(2026, 11, 24, 9, 0, 0, tzinfo=SHANGHAI_TZ).timestamp()
        excerpts = tmp / "excerpts"
        codex = tmp / "codex" / "2026" / "11" / "21"
        agy = tmp / "agy" / "sess-agy-1" / ".system_generated" / "logs"
        state_file = tmp / "state.json"
        excerpts.mkdir(parents=True)
        codex.mkdir(parents=True)
        agy.mkdir(parents=True)

        # 1. Truncated Lmemory excerpt for sess-agy-1
        exc_file = excerpts / "2026-11-24｜geo报告改版（sess-agy-1）.md"
        exc_file.write_text(
            "---\n"
            "agent: antigravity\n"
            "session: sess-agy-1\n"
            "project: html-report-generator-master\n"
            "title: geo报告改版\n"
            "---\n\n"
            "- **问**（08:00）：分析每个页面要怎么改，先告诉我\n"
            "  **答**：开头部分被截断了…\n",
            encoding="utf-8",
        )
        os.utime(exc_file, (now_ts - 600, now_ts - 600))

        # 2. Raw Antigravity transcript with full tail containing the open TODO
        long_reply = ("说明文字 " * 400) + "\n最终待你拍板：1) 确认封面蓝色色号；2) 确认是否推送到生产。"
        agy_file = agy / "transcript.jsonl"
        agy_file.write_text(
            json.dumps({"type": "USER_INPUT", "content": "<USER_REQUEST>分析每个页面要怎么改</USER_REQUEST>"})
            + "\n"
            + json.dumps({"type": "PLANNER_RESPONSE", "content": long_reply})
            + "\n",
            encoding="utf-8",
        )
        os.utime(agy_file, (now_ts - 600, now_ts - 600))

        # 3. Codex session created three days before the incremental cutoff day
        codex_id = "01a20b99-1111-2222-3333-444455556666"
        codex_file = codex / f"rollout-2026-11-21T08-30-00-{codex_id}.jsonl"
        codex_file.write_text(
            json.dumps({"type": "session_meta", "payload": {"id": codex_id, "cwd": "/Users/demo/projects/sample-project", "originator": "Codex Desktop"}})
            + "\n"
            + json.dumps({"type": "response_item", "payload": {"type": "message", "role": "user", "content": [{"type": "input_text", "text": "重新提交审核"}]}})
            + "\n"
            + json.dumps({"type": "response_item", "payload": {"type": "message", "role": "assistant", "content": [{"type": "output_text", "text": "已重提审核，明天记得复查微信后台审核结果。"}]}})
            + "\n",
            encoding="utf-8",
        )
        os.utime(codex_file, (now_ts - 300, now_ts - 300))

        noise_file = excerpts / "2026-11-24｜请严格按以下防限流（noise-1）.md"
        noise_file.write_text(
            "---\nagent: antigravity\nsession: noise-1\nproject: x-ai-blogger\ntitle: 请严格按以下防限流\n---\n- **问**（08:00）：发帖\n  **答**：已排期\n",
            encoding="utf-8",
        )
        os.utime(noise_file, (now_ts - 200, now_ts - 200))
        for name, title, ask in (
            ("long-title-noise", "x" * 120 + " [ZEROGROK", "普通提问"),
            ("long-ask-noise", "普通标题", "x" * ASK_CLIP + " <paseo-system"),
        ):
            excerpt = excerpts / f"2026-11-24｜{name}.md"
            excerpt.write_text(
                f"---\nsession: {name}\nproject: sample-project\ntitle: {title}\n"
                f"---\n- **问**：{ask}\n",
                encoding="utf-8",
            )
            os.utime(excerpt, (now_ts - 200, now_ts - 200))

        # Initial run => 7d window
        res1 = scan_conversations(
            excerpts_dir=excerpts,
            codex_dir=tmp / "codex",
            agy_dir=tmp / "agy",
            cursor_dir=tmp / "cursor",
            claude_dir=tmp / "claude",
            state_file=state_file,
            now_ts=now_ts,
        )
        assert res1["window_mode"] == "initial_7d", res1["window_mode"]
        assert res1["total_sessions"] == 2, res1["total_sessions"]
        assert res1["raw_tail_backfills"] == 2, res1["raw_tail_backfills"]
        agy_item = res1["projects"]["html-report-generator-master"][0]
        assert agy_item["source"] == "lmemory+raw-tail", agy_item["source"]
        assert "最终待你拍板" in agy_item["tail_turns"][-1]["answer"], agy_item["tail_turns"]
        assert "sample-project" in res1["projects"]
        assert "x-ai-blogger" not in res1["projects"]
        assert is_noise("普通会话", "daily-todo-reminder")
        assert is_noise("普通会话", "lmemory-llm-worker")
        assert is_noise("普通会话", "var-folders-demo-agb-live-123")
        assert is_noise("委派任务 [ZEROGROK handoff", "sample-project")
        assert is_noise("普通会话", "sample-project", "上下文 <paseo-system")

        # A fresh excerpt still needs the original path linked on the next scan.
        codex_excerpt = excerpts / "2026-11-24｜重新提交审核.md"
        codex_excerpt.write_text(
            f"---\nagent: codex\nsession: {codex_id}\nproject: sample-project\n"
            "title: 重新提交审核\n---\n- **问**：重新提交审核\n",
            encoding="utf-8",
        )
        os.utime(codex_excerpt, (now_ts - 250, now_ts - 250))
        stale_codex_file = codex / "rollout-stale.jsonl"
        stale_codex_file.touch()
        os.utime(stale_codex_file, (now_ts - 3601, now_ts - 3601))
        (codex / "rollout-missing.jsonl").symlink_to(codex / "missing.jsonl")

        save_state(state_file, now_ts)
        res2 = scan_conversations(
            excerpts_dir=excerpts,
            codex_dir=tmp / "codex",
            agy_dir=tmp / "agy",
            cursor_dir=tmp / "cursor",
            claude_dir=tmp / "claude",
            state_file=state_file,
            now_ts=now_ts + 86400,
        )
        assert res2["window_mode"] == "incremental", res2["window_mode"]
        assert res2["window_hours"] == 25.0, res2["window_hours"]
        assert res2["projects"]["sample-project"][0]["raw_path"] == str(codex_file)
        assert iter_codex_files(tmp / "codex", now_ts - 3600, now_ts + 86400) == [
            (codex_file, now_ts - 300)
        ]

        for i in range(123):
            project = "sample-project" if i < 2 else "unknown"
            mtime = now_ts - 900 - i if i < 2 else now_ts + i
            excerpt = excerpts / f"2026-11-24｜overflow-{i}.md"
            excerpt.write_text(
                f"---\nsession: overflow-{i}\nproject: {project}\ntitle: 检查待办\n"
                "---\n- **问**：检查待办\n",
                encoding="utf-8",
            )
            os.utime(excerpt, (mtime, mtime))
        res3 = scan_conversations(
            excerpts_dir=excerpts,
            codex_dir=tmp / "codex",
            agy_dir=tmp / "agy",
            cursor_dir=tmp / "cursor",
            claude_dir=tmp / "claude",
            state_file=state_file,
            now_ts=now_ts + 55 * 3600,
        )
        assert res3["window_mode"] == "incremental" and res3["window_hours"] == 56.0
        assert res3["total_sessions"] == 125 and res3["shown_sessions"] == 112
        assert len(res3["projects"]["html-report-generator-master"]) == 1
        assert [s["session_id"] for s in res3["projects"]["sample-project"]] == [codex_id, "overflow-0"]
        assert res3["projects"]["unknown"][-1]["session_id"] == "overflow-14"

    with tempfile.TemporaryDirectory(prefix="todo-poll-test-") as td:
        tmp = Path(td)
        vault = tmp / "vault"
        excerpts = vault / "05 时间日志/会话摘录/2025"
        excerpts.mkdir(parents=True)
        logs = tmp / ".codex/sessions/2025/02/03"
        logs.mkdir(parents=True)
        now = time.time()
        since = int(now) - 60
        repo = tmp / "projects/Lmemory"
        repo.mkdir(parents=True)
        def git(*args: str, input_text: str | None = None) -> str:
            return subprocess.run(
                ["/usr/bin/git", "-C", str(repo), "-c", "user.name=Fixture", "-c", "user.email=test@example.invalid", *args],
                input=input_text, capture_output=True, text=True, check=True,
            ).stdout.strip()
        git("init")
        tree = git("mktree", input_text="")
        commit = git("commit-tree", tree, "-m", "Release")
        git("update-ref", "refs/heads/fixture", commit)
        git("tag", "v2.1.4", commit)

        def rollout(prefix: str, ask: str, *, workdir: Path | None = None, command: str = "git status",
                    mtime: float = now) -> None:
            sid = f"{prefix}-0000-0000-0000-000000000001"
            path = logs / f"rollout-2025-02-03T08-00-00-{sid}.jsonl"
            payload = [
                {"type": "session_meta", "payload": {"id": sid, "cwd": str(tmp / "测试"), "timestamp": fmt_iso(now)}},
                {"type": "event_msg", "payload": {"type": "user_message", "message": ask}},
            ]
            if workdir or command != "git status":
                payload.append({"type": "response_item", "payload": {
                    "type": "function_call", "name": "exec_command",
                    "arguments": json.dumps({"cmd": command, "workdir": str(workdir or tmp / "测试")}),
                }})
            path.write_text("\n".join(map(json.dumps, payload)), encoding="utf-8")
            os.utime(path, (mtime, mtime))

        rollout("abc10001", "核对本轮构建进展", workdir=repo, mtime=since)
        rollout("abc10002", f"无关对话，仅提了一下 {repo}")
        rollout("abc10003", "发布 Lmemory v2.1.4")
        rollout("abc10004", "尝试发布 Lmemory v9.9.9")
        rollout("abc10005", "旧对话", mtime=since - 1)
        rollout("abc10006", "只是打印一条命令", command=f"printf '%s\\n' 'example; cd {repo}; ignored'")
        rollout("abc10007", "执行本地工作目录中的命令", command=f"cd {shlex.quote(str(repo))}&&git status")
        rollout("abc10008", "一次找不到文件的读取", workdir=repo / "nonexistent.md")
        for i, noise in enumerate(("[TodoNotch-Completion-Check]", "[ZEROGROK", "<paseo-system",
                                   "lmemory-llm-fixture", "var-folders-x-agb-live-fixture")):
            rollout(f"abc2000{i}", f"模拟 {noise}", workdir=repo)
        (excerpts / "2025-02-03｜old-directory.md").write_text(
            "---\nagent: cursor\nsession: abc30001-0123\nproject: Lmemory\n---\n"
            "- **问**（08:00）：核对新修改\n",
            encoding="utf-8",
        )
        scanner = tmp / "scan_todos.py"
        scanner.write_bytes(Path(__file__).read_bytes())
        state = scanner.with_name("state.json")
        state.write_bytes(b'{"unchanged":true}')
        cmd = [sys.executable, str(scanner), "--poll-json", "--vault", str(vault), "--since", str(since)]
        result = subprocess.run(cmd, env={**os.environ, "HOME": str(tmp)}, capture_output=True, text=True, check=True)
        poll = {s["session_id"][:8]: s for s in json.loads(result.stdout)["sessions"]}
        assert set(poll) == {"abc10001", "abc10002", "abc10003", "abc10004", "abc10006", "abc10007", "abc10008", "abc30001"}, poll.keys()
        assert poll["abc10001"]["project"] == poll["abc10003"]["project"] == "Lmemory"
        assert not poll["abc10002"]["related_projects"] and not poll["abc10004"]["related_projects"]
        assert not poll["abc10006"]["related_projects"]
        assert poll["abc10007"]["related_projects"] == ["Lmemory"] and not poll["abc10008"]["related_projects"]
        assert poll["abc10001"]["mtime"] == since and poll["abc10001"]["raw_path"].find("/2025/") >= 0
        assert state.read_bytes() == b'{"unchanged":true}'
        refused = subprocess.run([*cmd, "--commit"], capture_output=True)
        assert refused.returncode != 0 and state.read_bytes() == b'{"unchanged":true}'

        target, source = tmp / "checklist.md", tmp / "prepared.md"
        target.write_bytes(b"old\n")
        source.write_bytes(b"new\n")
        expected = hashlib.sha256(target.read_bytes()).hexdigest()
        cmd = [sys.executable, str(scanner), "--locked-write", str(target), "--from-file", str(source),
               "--expect-sha256", expected]
        with open(str(target) + ".lock", "a+b") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            try:
                proc.wait(timeout=0.2)
                raise AssertionError("locked writer did not block")
            except subprocess.TimeoutExpired:
                assert target.read_bytes() == b"old\n"
                target.write_bytes(b"another writer\n")
        _, stderr = proc.communicate(timeout=5)
        assert proc.returncode == 3, stderr
        assert target.read_bytes() == b"another writer\n"
        cmd[-1] = hashlib.sha256(target.read_bytes()).hexdigest()
        subprocess.run(cmd, capture_output=True, check=True)
        assert target.read_bytes() == source.read_bytes()
    print("SELF_TEST_OK")


def locked_write_todo_md(target_path: Path, data: bytes, expected: str | None = None) -> bool:
    """Replace a checklist under the shared lock, optionally rejecting a stale snapshot."""
    target_path = target_path.resolve()
    with open(str(target_path) + ".lock", "a+b") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        try:
            current = target_path.read_bytes()
        except FileNotFoundError:
            current = None
        actual = "missing" if current is None else hashlib.sha256(current).hexdigest()
        if expected is not None and expected != actual:
            return False
        mode = 0o600 if current is None else stat.S_IMODE(target_path.stat().st_mode)
        with tempfile.NamedTemporaryFile(dir=target_path.parent, prefix=f".{target_path.name}.", delete=False) as tmp:
            temp_path = Path(tmp.name)
            try:
                os.fchmod(tmp.fileno(), mode)
                tmp.write(data)
                tmp.flush()
                os.fsync(tmp.fileno())
                os.replace(temp_path, target_path)
            finally:
                temp_path.unlink(missing_ok=True)
        return True


def write_initial_todo_md_if_missing(result: dict[str, Any], target_path: Path) -> bool:
    """Create an initial 每日待办.md from scanned multi-agent conversations when missing."""
    try:
        current = target_path.read_bytes()
    except FileNotFoundError:
        current = None
    if current is not None and len(current) > 20:
        return False
    target_path.parent.mkdir(parents=True, exist_ok=True)
    personal_kw = re.compile(r"拍板|确认|登录|扫码|审核|三方|接口|密钥|Key|草稿|发邮件|授权")
    project_kw = re.compile(r"未提交|未推送|未部署|待验收|待复查|待联调|报错|失败|暂时没数据|先空着|进行中|待完成")
    personal_lines: list[str] = []
    project_lines: list[str] = []
    for proj, items in result.get("projects", {}).items():
        if proj == "unknown":
            continue
        for it in items:
            turns = it.get("tail_turns") or []
            if not turns:
                continue
            blob = "\n".join((t.get("ask", "") + "\n" + t.get("answer", "")) for t in turns)
            sid = str(it.get("session_id", ""))[:8]
            day = str(it.get("updated_at", ""))[:10]
            agent = it.get("agent", "agent")
            title = str(it.get("title", "")).strip()
            in_progress = (turns[-1].get("answer", "").strip() == "")
            entry = f"- [ ] **[{proj}]** {title} — 来源：`{day} {agent} ({sid})`"
            if personal_kw.search(blob) and len(personal_lines) < 12:
                personal_lines.append(entry)
            elif (in_progress or project_kw.search(blob)) and len(project_lines) < 12:
                project_lines.append(entry)

    now_iso = result.get("scanned_at") or fmt_iso(time.time())
    lines = [
        "---",
        "title: 每日待办",
        "type: daily-todo",
        f"updated_at: {now_iso}",
        f"window_mode: {result.get('window_mode', 'initial_7d')}",
        "---",
        "",
        "# 每日待办（跨项目对话自动初始化）",
        "",
        f"> 初始化时间：`{now_iso[:16].replace('T', ' ')}`（自动扫描近 7 天多 Agent 会话，共命中 {result.get('total_sessions', 0)} 条有效会话）。",
        "",
        "## 待你亲自处理（需拍板 / 登录 / 验收 / 外部跟进）",
        "",
        *(personal_lines or ["- （暂未识别到待亲自处理事项）"]),
        "",
        "## 进行中 / 未收尾项目任务",
        "",
        *(project_lines or ["- （暂未识别到未收尾项目任务）"]),
        "",
        "## 今日已自动消项（最近完成）",
        "",
        "- （首次初始化建池）",
        "",
    ]
    expected = "missing" if current is None else hashlib.sha256(current).hexdigest()
    return locked_write_todo_md(target_path, "\n".join(lines).encode("utf-8"), expected)


def main() -> int:
    ap = argparse.ArgumentParser(description="Scan cross-project conversations for daily unfinished tasks.")
    ap.add_argument("--self-test", action="store_true", help="Run built-in assertions")
    ap.add_argument("--hours", type=float, default=None, help="Override lookback window in hours")
    ap.add_argument("--poll-json", action="store_true", help="Print intraday evidence without advancing the daily watermark")
    ap.add_argument("--vault", type=Path, default=None, help="Vault to read; defaults to the configured vault")
    ap.add_argument("--since", type=float, help="Include evidence files modified since this Unix timestamp")
    ap.add_argument("--locked-write", type=Path, metavar="TARGET", help="Atomically write a checklist under TARGET.lock")
    ap.add_argument("--from-file", type=Path, metavar="SOURCE", help="Prepared Markdown for --locked-write")
    ap.add_argument("--expect-sha256", help="Reject stale --locked-write input; use missing for a new checklist")
    ap.add_argument("--sync-lmemory", action="store_true", help="Run local Lmemory intraday import first")
    ap.add_argument("--commit", action="store_true", help="Advance state.json watermark to now")
    ap.add_argument("--out", default="", help="Write full JSON output to this file and print compact summary")
    ap.add_argument("--bootstrap-todo-md", default="", help="If target 每日待办.md does not exist, generate initial checklist from scan")
    ap.add_argument("--notify", action="store_true", help="Send a macOS notification")
    ap.add_argument("--title", default="每日待办提醒", help="Notification title")
    ap.add_argument("--message", default="", help="Notification message")
    args = ap.parse_args()

    if args.poll_json:
        if (args.since is None or not math.isfinite(args.since) or args.since < 0 or args.commit
                or args.out or args.bootstrap_todo_md or args.locked_write or args.notify or args.hours is not None):
            ap.error("--poll-json requires a nonnegative --since and cannot be combined with daily write modes")
        vault = (args.vault or DEFAULT_VAULT).expanduser()
        result = scan_conversations(
            excerpts_dir=vault / "05 时间日志/会话摘录", vault=vault,
            since_ts=args.since, do_sync=args.sync_lmemory,
        )
        print(json.dumps(result, ensure_ascii=False))
        return 0
    if args.locked_write is not None:
        if args.from_file is None:
            ap.error("--locked-write requires --from-file")
        if args.expect_sha256 and not re.fullmatch(r"(?:[0-9a-f]{64}|missing)", args.expect_sha256):
            ap.error("--expect-sha256 must be a lowercase SHA-256 or missing")
        payload = args.from_file.expanduser().read_bytes()
        payload.decode("utf-8")
        if not locked_write_todo_md(args.locked_write.expanduser(), payload, args.expect_sha256):
            print("Checklist changed since it was read. Re-read and merge before retrying.", file=sys.stderr)
            return 3
        return 0
    if args.since is not None or args.from_file is not None or args.expect_sha256 is not None:
        ap.error("--since requires --poll-json; --from-file and --expect-sha256 require --locked-write")

    if args.self_test:
        run_self_test()
        return 0
    if args.notify:
        res = send_macos_notification(args.title, args.message or "今日跨项目待办清单已更新")
        print(json.dumps(res, ensure_ascii=False))
        return 0 if res["ok"] else 1
    if args.commit and args.hours is None and not args.sync_lmemory and not args.out:
        save_state(DEFAULT_STATE_FILE, time.time())
        print(json.dumps({"committed": True, "state_file": str(DEFAULT_STATE_FILE)}, ensure_ascii=False))
        return 0

    vault = (args.vault or DEFAULT_VAULT).expanduser()
    result = scan_conversations(
        excerpts_dir=vault / "05 时间日志/会话摘录", vault=vault,
        hours_override=args.hours, do_sync=args.sync_lmemory,
    )
    bootstrapped_md = False
    if args.bootstrap_todo_md:
        bootstrapped_md = write_initial_todo_md_if_missing(result, Path(args.bootstrap_todo_md))
    if args.commit:
        save_state(
            DEFAULT_STATE_FILE,
            time.time(),
            {"total_sessions": result["total_sessions"], "counts_by_agent": result["counts_by_agent"]},
        )
    if args.out:
        out_path = Path(args.out)
        out_path.parent.mkdir(parents=True, exist_ok=True)
        out_path.write_text(json.dumps(result, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        summary = {k: v for k, v in result.items() if k != "projects"}
        summary["project_counts"] = {p: len(v) for p, v in result["projects"].items()}
        summary["out_file"] = str(out_path)
        summary["bootstrapped_todo_md"] = bootstrapped_md
        print(json.dumps(summary, ensure_ascii=False, indent=2))
    else:
        print(json.dumps(result, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
