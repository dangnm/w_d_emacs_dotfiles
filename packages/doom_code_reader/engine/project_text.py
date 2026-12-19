"""Whether a text appears in a project's files.

A diagram may say what the reader sees on a screen, such as a button's text. The engine checks
that the text is in the project, so an invented label is caught.
"""

from __future__ import annotations

import os
import subprocess
from pathlib import Path

SEARCH_TIMEOUT_SECONDS = 20
MAX_FILE_BYTES = 1_000_000
MAX_FILES = 20_000
# Folders that hold no source of the project, so they are not read.
SKIPPED_FOLDERS = frozenset({".git", "node_modules", "dist", "build", ".next", "coverage"})
# The exit status of git when the folder is not a repository.
_NOT_A_REPOSITORY = 128


def contains(root: str, text: str) -> bool | None:
    """Return True when TEXT is in a file of the project at ROOT, and False when it is in none.

    Returns None when the project cannot be searched. A git repository is searched with ``git grep``,
    which reads the files it tracks, so a file that is not yet added is not found. Any other folder
    is read file by file, without the folders in SKIPPED_FOLDERS.
    """
    if not text:
        return None
    try:
        result = subprocess.run(["git", "-C", root, "grep", "-q", "-F", "-e", text, "--", "."],
                                capture_output=True, timeout=SEARCH_TIMEOUT_SECONDS, check=False)
    except (OSError, subprocess.SubprocessError):
        return None
    if result.returncode in (0, 1):
        return result.returncode == 0
    if result.returncode != _NOT_A_REPOSITORY:
        return None
    return _search_files(Path(root), text)


def _search_files(base: Path, text: str) -> bool | None:
    if not base.is_dir():
        return None
    seen = 0
    for folder, folders, files in os.walk(base):
        folders[:] = [name for name in folders if name not in SKIPPED_FOLDERS]
        for name in files:
            seen += 1
            if seen > MAX_FILES:
                return None
            path = Path(folder, name)
            try:
                if path.stat().st_size > MAX_FILE_BYTES:
                    continue
                if text in path.read_text(encoding="utf-8", errors="ignore"):
                    return True
            except OSError:
                continue
    return False
