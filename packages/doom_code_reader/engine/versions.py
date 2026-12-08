"""Versions of a file: the content it had, named by git's blob id, and where that content is.

A blob id is git's name for the bytes of one file: the SHA-1 of ``blob <size>\\0`` and the bytes.
The same content has the same id on every branch and commit, so an explanation is kept under the
id of the content it explains (see engine/cache.py). Versions are then only pointers:

- ``commits/<commit>/index.json`` lists the explained files whose content was the commit's, and the
  main branch's commit has its own index in the same way.
- ``<file>/.versions.json`` lists the recent working copies of a file, that is content no commit
  has yet. Only the last ``WORKING_KEEP`` are kept. An older one is removed unless a commit index
  still names it.

The git calls here run in the project root, and they fail quietly: outside a repository, nothing
is a commit, and every content is a working copy.
"""

from __future__ import annotations

import hashlib
import json
import logging
import re
import subprocess
from pathlib import Path
from typing import Any, Iterator

from engine import changed_files
from engine.cache import ExplanationCache, read_text

log = logging.getLogger(__name__)

# The text of the content an explanation was made from, kept beside the explanation.
SOURCE_NAME = "source.txt"
VERSIONS_NAME = ".versions.json"
INDEX_NAME = "index.json"
# The most recent working copies kept for each file. Older ones are pruned (see Versions.record).
WORKING_KEEP = 10
# The commits whose content of a file is looked at, newest first, when a base is chosen.
HISTORY_LIMIT = 30
_GIT_TIMEOUT_S = 15
_HEX40 = re.compile(r"^[0-9a-f]{40}$")


def blob_id(text: str) -> str:
    """Return git's blob id of TEXT, as the content is written to disk (UTF-8, as sent)."""
    data = text.encode("utf-8", errors="replace")
    return hashlib.sha1(b"blob %d\x00" % len(data) + data).hexdigest()


def _git(root: str, *args: str) -> str | None:
    """Return the output of a git command in ROOT, or None when it fails."""
    try:
        done = subprocess.run(["git", "-C", root, *args], capture_output=True, text=True,
                              timeout=_GIT_TIMEOUT_S, check=False)
    except (OSError, subprocess.SubprocessError):
        return None
    return done.stdout.strip() if done.returncode == 0 else None


def head_commit(root: str) -> str | None:
    """Return the full SHA of the checked-out commit, or None outside a repository with commits."""
    found = _git(root, "rev-parse", "--verify", "-q", "HEAD^{commit}")
    return found if found and _HEX40.match(found) else None


def main_commit(root: str) -> str | None:
    """Return the full SHA of the main branch's commit, or None when the main branch is unknown."""
    name = changed_files.default_branch(Path(root))
    if not name:
        return None
    found = _git(root, "rev-parse", "--verify", "-q", f"{name}^{{commit}}")
    return found if found and _HEX40.match(found) else None


def blob_at(root: str, commit: str, relpath: str) -> str | None:
    """Return the blob id of RELPATH at COMMIT, or None when the file is not in that commit."""
    found = _git(root, "rev-parse", "--verify", "-q", f"{commit}:./{relpath}")
    return found if found and _HEX40.match(found) else None


def history(root: str, relpath: str) -> list[str]:
    """Return the commits that changed RELPATH, newest first, following renames.

    Only commits reachable from HEAD are listed. The list is empty outside a repository.
    """
    out = _git(root, "log", "--follow", "--format=%H", f"--max-count={HISTORY_LIMIT}", "HEAD", "--", relpath)
    if not out:
        return []
    return [line for line in out.splitlines() if _HEX40.match(line)]


def is_blob(name: str) -> bool:
    """Return True when NAME is a blob id, as the name of a version folder is."""
    return bool(_HEX40.match(name))


def _read_json(path: Path) -> dict[str, Any]:
    text = read_text(path)
    if text is None:
        return {}
    try:
        data = json.loads(text)
    except ValueError:
        log.warning("ignoring an unreadable version index")
        return {}
    return data if isinstance(data, dict) else {}


def indexed_files(cache: ExplanationCache, project_root: str, commit: str) -> dict[str, str]:
    """Return the explained files of COMMIT, each with the content it had there, as path to blob id."""
    files = _read_json(cache.commit_folder(project_root, commit) / INDEX_NAME).get("files")
    if not isinstance(files, dict):
        return {}
    return {path: blob for path, blob in files.items() if isinstance(blob, str) and _HEX40.match(blob)}


class Versions:
    """The bookkeeping of versions in the cache: commit indexes, working copies, and base candidates."""

    def __init__(self, cache: ExplanationCache) -> None:
        self._cache = cache

    def record(self, root: str, relpath: str, blob: str) -> None:
        """Note that the content BLOB of RELPATH has an explanation.

        The content goes into the index of HEAD, and into the index of the main branch, when the
        file has that content there. Any other content is a working copy, and the file's working
        copies are pruned to the last ``WORKING_KEEP``.
        """
        head = head_commit(root)
        main = main_commit(root)
        head_blob = blob_at(root, head, relpath) if head else None
        main_blob = blob_at(root, main, relpath) if main else None
        if head and blob == head_blob:
            self._index(root, head, relpath, blob)
        if main and blob == main_blob:
            self._index(root, main, relpath, blob)
        if blob not in (head_blob, main_blob):
            self._add_working(root, relpath, blob, keep={head_blob, main_blob})

    def recent_working(self, root: str, relpath: str) -> list[str]:
        """Return the recent working copies of RELPATH, oldest first."""
        listed = _read_json(self._versions_path(root, relpath)).get("working", [])
        return [blob for blob in listed if isinstance(blob, str) and _HEX40.match(blob)]

    def base_candidates(self, root: str, relpath: str, current: str) -> Iterator[str]:
        """Yield the contents of RELPATH that an explanation could be carried over from, newest first.

        The recent working copies come first, then the content the file had in the commits that
        changed it. ``current`` is left out. The commits are read lazily, so git is asked only as far
        as the first candidate that has an explanation.
        """
        seen = {current}
        for blob in reversed(self.recent_working(root, relpath)):
            if blob not in seen:
                seen.add(blob)
                yield blob
        for commit in history(root, relpath):
            blob = blob_at(root, commit, relpath)
            if blob and blob not in seen:
                seen.add(blob)
                yield blob

    def _versions_path(self, root: str, relpath: str) -> Path:
        return self._cache.file_folder(root, relpath) / VERSIONS_NAME

    def _index(self, root: str, commit: str, relpath: str, blob: str) -> None:
        path = self._cache.commit_folder(root, commit) / INDEX_NAME
        data = _read_json(path)
        files = data.get("files") if isinstance(data.get("files"), dict) else {}
        files[relpath] = blob
        data = {"commit": commit, "files": files}
        self._cache.put(path, json.dumps(data, indent=2, sort_keys=True) + "\n")

    def _referenced(self, root: str, relpath: str, blob: str) -> bool:
        """Return True when a commit index names BLOB for RELPATH."""
        for index in self._cache.commit_indexes(root):
            files = _read_json(index).get("files")
            if isinstance(files, dict) and files.get(relpath) == blob:
                return True
        return False

    def _add_working(self, root: str, relpath: str, blob: str, keep: set[str | None]) -> None:
        listed = [item for item in self.recent_working(root, relpath) if item != blob]
        listed.append(blob)
        if len(listed) > WORKING_KEEP:
            for old in listed[:-WORKING_KEEP]:
                if old not in keep and not self._referenced(root, relpath, old):
                    self._cache.remove_version(root, relpath, old)
            listed = listed[-WORKING_KEEP:]
        self._cache.put(self._versions_path(root, relpath),
                        json.dumps({"working": listed}, indent=2) + "\n")
