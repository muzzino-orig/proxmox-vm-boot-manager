#!/usr/bin/env python3
"""PreToolUse hook guarding full-file reads of Graphify-indexed source files.

Fail-open by design: any unexpected error returns {"decision": "allow"} with
exit code 0 so a broken hook never blocks tool execution.
"""

from __future__ import annotations

import hashlib
import json
import os
import sys
import tempfile
from pathlib import Path

CODE_EXTENSIONS = {
    ".ts",
    ".tsx",
    ".js",
    ".jsx",
    ".mjs",
    ".cjs",
    ".sh",
    ".bash",
    ".sql",
    ".py",
    ".go",
    ".rs",
}
MIN_GUARD_LINES = 151
GRAPH_SERVER = "proxmox-code-intel_graphify"
GRAPH_REL = Path("graphify-out") / "graph.json"


def emit(payload: dict[str, str]) -> None:
    sys.stdout.write(json.dumps(payload))
    sys.stdout.flush()


def allow() -> None:
    emit({"decision": "allow"})


def deny(reason: str) -> None:
    emit({"decision": "deny", "reason": reason})


def count_lines(file_path: Path) -> int:
    with file_path.open("rb") as fh:
        data = fh.read()
    if not data:
        return 0
    return data.count(b"\n") + (0 if data.endswith(b"\n") else 1)


def find_workspace_root(target: Path, candidates: list[str]) -> Path | None:
    for raw in candidates:
        if not raw:
            continue
        root = Path(raw).resolve()
        try:
            target.relative_to(root)
        except ValueError:
            continue
        if (root / GRAPH_REL).is_file():
            return root
    return None


def get_cache_path(graph_path: Path, artifact_dir: str) -> Path:
    if artifact_dir:
        return Path(artifact_dir) / "scratch" / "graphify_indexed_files_cache.json"
    digest = hashlib.sha256(str(graph_path).encode("utf-8")).hexdigest()[:16]
    return Path(tempfile.gettempdir()) / f"graphify_indexed_files_cache_{digest}.json"


def load_indexed_files(graph_path: Path, artifact_dir: str) -> set[str]:
    stat = graph_path.stat()
    cache_path = get_cache_path(graph_path, artifact_dir)
    graph_key = str(graph_path)

    try:
        if cache_path.is_file():
            cached = json.loads(cache_path.read_text(encoding="utf-8"))
            if (
                cached.get("graphPath") == graph_key
                and cached.get("mtimeNs") == stat.st_mtime_ns
                and cached.get("size") == stat.st_size
                and isinstance(cached.get("files"), list)
            ):
                return set(cached["files"])
    except Exception:
        pass

    data = json.loads(graph_path.read_text(encoding="utf-8"))
    files = sorted(
        {
            str(node["source_file"]).replace("\\", "/").lstrip("./")
            for node in data.get("nodes", [])
            if isinstance(node, dict) and node.get("source_file")
        }
    )

    try:
        cache_path.parent.mkdir(parents=True, exist_ok=True)
        cache_path.write_text(
            json.dumps(
                {
                    "graphPath": graph_key,
                    "mtimeNs": stat.st_mtime_ns,
                    "size": stat.st_size,
                    "files": files,
                }
            ),
            encoding="utf-8",
        )
    except Exception:
        pass

    return set(files)


def graphify_used_in_current_turn(transcript_path: str) -> bool:
    if not transcript_path:
        return False
    tpath = Path(transcript_path)
    if not tpath.is_file():
        return False

    lines = tpath.read_text(encoding="utf-8", errors="ignore").splitlines()
    for line in reversed(lines):
        if not line.strip():
            continue
        try:
            entry = json.loads(line)
        except Exception:
            continue

        if entry.get("type") == "USER_INPUT":
            return False

        if entry.get("type") != "PLANNER_RESPONSE":
            continue

        for call in entry.get("tool_calls") or []:
            if not isinstance(call, dict) or call.get("name") != "call_mcp_tool":
                continue
            args = call.get("args") or {}
            if isinstance(args, str):
                try:
                    args = json.loads(args)
                except Exception:
                    continue
            if not isinstance(args, dict):
                continue
            if args.get("ServerName") == GRAPH_SERVER and args.get("ToolName") != "graph_stats":
                return True

    return False


def main() -> None:
    raw = sys.stdin.read()
    if not raw.strip():
        allow()
        return

    payload = json.loads(raw)
    if not isinstance(payload, dict):
        allow()
        return

    tool_args = (payload.get("toolCall") or {}).get("args") or {}
    if not isinstance(tool_args, dict):
        allow()
        return

    target_raw = tool_args.get("Path") or tool_args.get("AbsolutePath") or tool_args.get("path") or ""
    if not isinstance(target_raw, str) or not target_raw:
        allow()
        return

    if tool_args.get("StartLine") is not None or tool_args.get("EndLine") is not None:
        allow()
        return

    cwd = payload.get("cwd") or ""
    workspace_paths = list(payload.get("workspacePaths") or [])
    if cwd and cwd not in workspace_paths:
        workspace_paths.append(cwd)

    target = Path(target_raw)
    if not target.is_absolute():
        base = Path(cwd) if cwd else Path.cwd()
        target = base / target
    target = target.resolve()

    if target.suffix.lower() not in CODE_EXTENSIONS:
        allow()
        return

    if not target.is_file():
        allow()
        return

    workspace_root = find_workspace_root(target, workspace_paths)
    if workspace_root is None:
        allow()
        return

    rel_path = target.relative_to(workspace_root).as_posix()

    if count_lines(target) < MIN_GUARD_LINES:
        allow()
        return

    graph_path = workspace_root / GRAPH_REL
    artifact_dir = payload.get("artifactDirectoryPath") or ""
    indexed_files = load_indexed_files(graph_path, artifact_dir)
    if rel_path not in indexed_files:
        allow()
        return

    transcript_path = payload.get("transcriptPath") or ""
    if graphify_used_in_current_turn(transcript_path):
        allow()
        return

    deny(
        f"Indexed source file '{rel_path}' (>150 lines) is in graphify-out/graph.json. "
        "Query proxmox-code-intel_graphify (query_graph / get_node / affected) first, "
        "then use read_file with explicit StartLine/EndLine ranges."
    )


if __name__ == "__main__":
    try:
        main()
    except Exception:
        allow()
        sys.exit(0)
