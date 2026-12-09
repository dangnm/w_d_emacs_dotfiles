"""The read-only tools of the API backend (Read, Grep, Glob), confined to the folders the reader allows.

The Claude Code CLI has these tools built in. Here they are ours, so the folder check is ours too.
A path is resolved, with symlinks followed, before it is compared with the allowed folders. So a link
inside the project cannot reach ~/.ssh or any other folder outside the allowed ones.
"""

from __future__ import annotations

import os
import re
import shutil
import subprocess
import time
from collections.abc import Sequence
from fnmatch import fnmatch
from pathlib import Path
from typing import Any

from engine.api.types import ToolSpec

READ_MAX_LINES = 2000
READ_MAX_CHARS = 120_000
READ_MAX_BYTES = 5 * 1024 * 1024
LINE_MAX_CHARS = 2000
GREP_MAX_MATCHES = 100
GREP_FILE_MAX_BYTES = 1024 * 1024
# A search that runs longer than this is stopped, and the matches found so far are returned.
GREP_TIME_LIMIT_S = 30.0
GLOB_MAX_RESULTS = 200
# Folders that hold generated or downloaded files, not code the reader is asked about.
SKIP_DIRS = frozenset({".git", "node_modules", "__pycache__", ".venv", "venv", ".tox", ".mypy_cache"})

_BINARY_PROBE_BYTES = 8192


def _resolved(path: Path) -> Path | None:
    try:
        return path.expanduser().resolve()
    except (OSError, RuntimeError):
        return None


class Sandbox:
    """The folders the read-only tools may reach, and the tools themselves."""

    def __init__(self, project_root: Path, folders: Sequence[Path] = ()) -> None:
        root = _resolved(project_root)
        if root is None:
            raise ValueError(f"the project root cannot be resolved: {project_root}")
        self.project_root = root
        roots = [root]
        for folder in folders:
            resolved = _resolved(folder)
            if resolved is not None and resolved not in roots:
                roots.append(resolved)
        self.roots = tuple(roots)

    def inside(self, path: Path) -> bool:
        """Return True when the resolved PATH is one of the allowed folders or inside one."""
        return any(path == root or root in path.parents for root in self.roots)

    def display(self, path: Path) -> str:
        """Return PATH relative to the project root when it is inside it, else absolute."""
        try:
            return str(path.relative_to(self.project_root))
        except ValueError:
            return str(path)

    def run(self, name: str, args: dict[str, Any]) -> tuple[str, bool]:
        """Run the tool NAME with ARGS. Return (text for the model, whether it is an error)."""
        handlers = {"Read": self._read, "Grep": self._grep, "Glob": self._glob}
        handler = handlers.get(name)
        if handler is None:
            return f"error: there is no tool named {name}", True
        try:
            return handler(args), False
        except (ValueError, OSError, RuntimeError, re.error) as exc:
            return f"error: {exc}", True

    # Path handling.

    def _resolve(self, raw: str) -> Path:
        candidate = Path(raw).expanduser()
        if not candidate.is_absolute():
            candidate = self.project_root / candidate
        resolved = candidate.resolve()
        if not self.inside(resolved):
            raise ValueError(f"{raw} is outside the folders this reader may read")
        return resolved

    # Read.

    def _read(self, args: dict[str, Any]) -> str:
        path = self._resolve(_text(args, "file_path"))
        if not path.is_file():
            raise ValueError(f"{self.display(path)} is not a file")
        if path.stat().st_size > READ_MAX_BYTES:
            raise ValueError(f"{self.display(path)} is larger than {READ_MAX_BYTES} bytes")
        data = path.read_bytes()
        if b"\0" in data[:_BINARY_PROBE_BYTES]:
            raise ValueError(f"{self.display(path)} is a binary file")
        lines = data.decode("utf-8", errors="replace").splitlines()
        if not lines:
            return "(the file is empty)"
        offset = _int(args, "offset", default=1, low=1, high=len(lines) + 1)
        limit = _int(args, "limit", default=READ_MAX_LINES, low=1, high=READ_MAX_LINES)
        out: list[str] = []
        chars = 0
        last = offset - 1
        for number in range(offset, min(offset + limit, len(lines) + 1)):
            text = lines[number - 1]
            if len(text) > LINE_MAX_CHARS:
                text = text[:LINE_MAX_CHARS] + " [line cut]"
            row = f"{number}\t{text}"
            chars += len(row) + 1
            if chars > READ_MAX_CHARS:
                out.append(f"[stopped at line {number - 1}: the output limit is {READ_MAX_CHARS} characters; "
                           f"read on with offset {number}]")
                return "\n".join(out)
            out.append(row)
            last = number
        if last < len(lines):
            out.append(f"[{len(lines) - last} more lines; read on with offset {last + 1}]")
        return "\n".join(out)

    # Grep.

    def _grep(self, args: dict[str, Any]) -> str:
        pattern = _text(args, "pattern")
        regex = re.compile(pattern)  # checked first, so a bad pattern is reported the same way by both searches
        base = self._resolve(args["path"]) if isinstance(args.get("path"), str) and args["path"] else self.project_root
        if not base.exists():
            raise ValueError(f"{self.display(base)} does not exist")
        name_glob = args.get("glob") if isinstance(args.get("glob"), str) and args["glob"] else None
        found = self._ripgrep(pattern, base, name_glob)
        if found is None:
            found = self._python_grep(regex, base, name_glob)
        return "\n".join(found) if found else "no matches"

    def _ripgrep(self, pattern: str, base: Path, name_glob: str | None) -> list[str] | None:
        """Return the matches found by ripgrep, or None when ripgrep is not installed or cannot run the pattern.

        ripgrep is much faster than the search in Python on a large project. It skips the files that .gitignore
        lists, and it does not follow symbolic links. Each match is still checked against the allowed folders.
        """
        program = shutil.which("rg")
        if program is None:
            return None
        command = [program, "--with-filename", "--line-number", "--no-heading", "--color", "never", "--null",
                   "--no-messages", "--hidden", "--max-filesize", "1M", "--regexp", pattern]
        for name in sorted(SKIP_DIRS):
            command += ["--glob", f"!{name}"]
        if name_glob:
            command += ["--glob", name_glob]
        command += ["--", str(base)]
        found: list[str] = []
        started = time.monotonic()
        with subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as proc:
            for raw in proc.stdout or []:
                # Each match is "path", a NUL byte, then "line:text".
                path_text, _, rest = raw.decode("utf-8", errors="replace").rstrip("\n").partition("\0")
                number, _, text = rest.partition(":")
                resolved = _resolved(Path(path_text)) if number.isdigit() else None
                if resolved is None or not self.inside(resolved):
                    continue
                shown = text if len(text) <= LINE_MAX_CHARS else text[:LINE_MAX_CHARS] + " [line cut]"
                found.append(f"{self.display(resolved)}:{number}: {shown}")
                if len(found) >= GREP_MAX_MATCHES:
                    found.append(f"[stopped at {GREP_MAX_MATCHES} matches; narrow the pattern or the path]")
                    break
                if time.monotonic() - started > GREP_TIME_LIMIT_S:
                    found.append("[stopped: the search took too long; narrow the path or the pattern]")
                    break
            if proc.poll() is None:
                proc.kill()
            code = proc.wait()
        if code not in (0, 1, -9) and not found:
            return None  # ripgrep could not run this pattern; the search in Python tries it
        return found

    def _python_grep(self, regex: re.Pattern[str], base: Path, name_glob: str | None) -> list[str]:
        """Return the matches of a search in Python. It is used when ripgrep is not installed."""
        files = [base] if base.is_file() else self._walk(base)
        matches: list[str] = []
        for path in files:
            if name_glob and not fnmatch(path.name, name_glob):
                continue
            try:
                if path.stat().st_size > GREP_FILE_MAX_BYTES:
                    continue
                data = path.read_bytes()
            except OSError:
                continue
            if b"\0" in data[:_BINARY_PROBE_BYTES]:
                continue
            for number, line in enumerate(data.decode("utf-8", errors="replace").splitlines(), start=1):
                if regex.search(line):
                    shown = line if len(line) <= LINE_MAX_CHARS else line[:LINE_MAX_CHARS] + " [line cut]"
                    matches.append(f"{self.display(path)}:{number}: {shown}")
                    if len(matches) >= GREP_MAX_MATCHES:
                        matches.append(f"[stopped at {GREP_MAX_MATCHES} matches; narrow the pattern or the path]")
                        return matches
        return matches

    def _walk(self, base: Path) -> list[Path]:
        """Return the files under BASE that are inside the allowed folders, following no symlink."""
        found: list[Path] = []
        for dirpath, dirnames, filenames in os.walk(base, followlinks=False):
            dirnames[:] = [name for name in dirnames if name not in SKIP_DIRS]
            for name in filenames:
                resolved = _resolved(Path(dirpath) / name)
                if resolved is not None and self.inside(resolved) and resolved.is_file():
                    found.append(resolved)
        return found

    # Glob.

    def _glob(self, args: dict[str, Any]) -> str:
        pattern = _text(args, "pattern")
        if pattern.startswith("/") or Path(pattern).is_absolute():
            raise ValueError("the pattern must be relative, such as **/*.py; use path for the folder")
        base = self._resolve(args["path"]) if isinstance(args.get("path"), str) and args["path"] else self.project_root
        if not base.is_dir():
            raise ValueError(f"{self.display(base)} is not a folder")
        found: dict[Path, float] = {}
        for match in base.glob(pattern):
            if SKIP_DIRS.intersection(match.relative_to(base).parts):
                continue
            resolved = _resolved(match)
            if resolved is None or not self.inside(resolved) or not resolved.is_file():
                continue
            found[resolved] = resolved.stat().st_mtime
        if not found:
            return "no files match"
        newest = sorted(found, key=lambda path: found[path], reverse=True)
        shown = [self.display(path) for path in newest[:GLOB_MAX_RESULTS]]
        if len(newest) > GLOB_MAX_RESULTS:
            shown.append(f"[{len(newest) - GLOB_MAX_RESULTS} more files; narrow the pattern or the path]")
        return "\n".join(shown)


def _text(args: dict[str, Any], key: str) -> str:
    value = args.get(key)
    if not isinstance(value, str) or not value:
        raise ValueError(f"{key} is required")
    return value


def _int(args: dict[str, Any], key: str, *, default: int, low: int, high: int) -> int:
    value = args.get(key, default)
    if isinstance(value, bool) or not isinstance(value, int):
        raise ValueError(f"{key} must be a whole number")
    return min(max(value, low), high)


TOOL_SPECS: tuple[ToolSpec, ...] = (
    ToolSpec(
        name="Read",
        description=("Read a text file of the project, or of a folder the reader may read. Lines are numbered "
                     f"from 1. Read at most {READ_MAX_LINES} lines at a time; use offset and limit for more."),
        input_schema={
            "type": "object",
            "properties": {
                "file_path": {"type": "string",
                              "description": "The file: a path relative to the project root, or absolute."},
                "offset": {"type": "integer", "description": "The first line to read, counted from 1."},
                "limit": {"type": "integer", "description": f"How many lines to read, at most {READ_MAX_LINES}."},
            },
            "required": ["file_path"],
        },
    ),
    ToolSpec(
        name="Grep",
        description=("Search the text of files for a regular expression (Python syntax). Each result is the file, "
                     "the line number and the line. Searches the project root unless path is given."),
        input_schema={
            "type": "object",
            "properties": {
                "pattern": {"type": "string", "description": "The regular expression to look for."},
                "path": {"type": "string", "description": "A file or folder to search. Default: the project root."},
                "glob": {"type": "string", "description": "Only files whose name matches this, such as *.py."},
            },
            "required": ["pattern"],
        },
    ),
    ToolSpec(
        name="Glob",
        description=("List files whose path matches a glob pattern, such as **/*.py or lib/*.el, newest first. "
                     "Searches the project root unless path is given."),
        input_schema={
            "type": "object",
            "properties": {
                "pattern": {"type": "string", "description": "The pattern, relative to the folder searched."},
                "path": {"type": "string", "description": "The folder to search. Default: the project root."},
            },
            "required": ["pattern"],
        },
    ),
)
