"""On-disk cache of explanation documents, laid out so that a person can browse it.

Layout::

    <cache>/<project name>-<6 hex of the project root>/
        commits/<full commit SHA>/
            changed_files.org       (the Changed files store of that commit, see engine/changed_store.py)
            index.json              (which explained files had this content at that commit)
            <name>.mmd              (a diagram of an answer in the store)
        <file path in the project>/
            .versions.json          (the recent working copies of this file, see engine/versions.py)
            <blob>/                 (one folder for each content the file has been explained with)
                source.txt          (the content itself, so a later version can be carried over)
                <scope>-<language>-<8 key chars>.org
                <name>.mmd          (a Mermaid diagram that an answer links to)

The blob is git's id of the file's content (see :func:`engine.versions.blob_id`), so the same
content has the same folder on every branch and commit. The scope is ``whole-file`` or
``lines-A-B``. Diagrams sit beside the documents in the same folder (see :mod:`engine.diagrams`).
The file name is short enough to read, but a lookup checks the full key, which is the ``#+KEY:``
line of the document (see :mod:`engine.org`). A name collision therefore cannot return the wrong
explanation.

A key covers everything that changes the answer: the blob, task, target, symbol, output language,
model, project root, file and the prompt fingerprint. Entries are written atomically (temp file plus
rename).
"""

from __future__ import annotations

import hashlib
import json
import logging
import os
import re
import shutil
import tempfile
from pathlib import Path
from typing import Any

from engine.diagrams import DIAGRAM_SUFFIX

log = logging.getLogger(__name__)

SUFFIX = ".org"
# Entries written before the browsable layout are JSON or sit in hash-prefix folders.
# They are never read, and clear() removes them.
_LEGACY_SUFFIX = ".json"
# The text of the content an explanation was made from (see SOURCE_NAME in engine/versions.py).
_SOURCE_SUFFIX = ".txt"
COMMITS_FOLDER = "commits"
_KEY_RE = re.compile(r"^[0-9a-f]{64}$")
_BLOB_RE = re.compile(r"^[0-9a-f]{40}$")
_COMMIT_RE = re.compile(r"^[0-9a-f]{40}$")
_UNSAFE_NAME = re.compile(r"[^A-Za-z0-9._-]+")
_KEY_LINE_LIMIT = 10
_DIAGRAM_FILE = re.compile(r"[A-Za-z0-9][A-Za-z0-9-]*\.mmd")


def make_key(parts: dict[str, Any]) -> str:
    """Stable SHA-256 over a canonical JSON encoding of ``parts``."""
    canonical = json.dumps(parts, sort_keys=True, ensure_ascii=False, separators=(",", ":"))
    return hashlib.sha256(canonical.encode("utf-8")).hexdigest()


def project_folder(project_root: str) -> str:
    """Return the folder name of a project: its directory name and a short hash of its path.

    The hash keeps two projects with the same directory name apart.
    """
    name = _UNSAFE_NAME.sub("-", os.path.basename(project_root.rstrip("/"))).strip("-.") or "project"
    digest = hashlib.sha256(project_root.encode("utf-8")).hexdigest()[:6]
    return f"{name}-{digest}"


def explanation_name(scope: str, language: str, key: str) -> str:
    """Return the file name of one explanation of a file."""
    safe_language = _UNSAFE_NAME.sub("-", language).strip("-") or "text"
    return f"{scope}-{safe_language}-{key[:8]}{SUFFIX}"


def _check_key(key: str) -> None:
    # The key becomes part of a file name, so only a well-formed key is accepted.
    if not _KEY_RE.fullmatch(key):
        raise ValueError("not a cache key")


class ExplanationCache:
    """Org documents, one file per explanation, under a folder for each content of each file."""

    def __init__(self, root: Path) -> None:
        self._root = root

    def file_folder(self, project_root: str, file_relpath: str) -> Path:
        """Return the folder of one file of a project. It holds one folder for each content of the file."""
        return self._root / project_folder(project_root) / file_relpath

    def explanation_folder(self, project_root: str, file_relpath: str, blob: str) -> Path:
        """Return the folder that holds the explanations and diagrams of one content of a file."""
        if not _BLOB_RE.fullmatch(blob):
            raise ValueError("not a blob id")
        return self.file_folder(project_root, file_relpath) / blob

    def location(self, project_root: str, file_relpath: str, scope: str, language: str, key: str,
                 blob: str) -> Path:
        """Return the file that holds the explanation with KEY, for the content BLOB. It need not exist yet."""
        _check_key(key)
        return self.explanation_folder(project_root, file_relpath, blob) / explanation_name(scope, language, key)

    def locate(self, project_root: str, file_relpath: str, key: str) -> tuple[Path, str] | None:
        """Return the file and text of the explanation with KEY, or None when there is none.

        The key names the content, so the explanation is looked for in every folder of the file.
        """
        _check_key(key)
        folder = self.file_folder(project_root, file_relpath)
        if not folder.is_dir():
            return None
        for path in sorted(folder.glob(f"*/*-{key[:8]}{SUFFIX}")):
            text = self._read(path)
            if text is not None and _has_key(text, key):
                return path, text
        return None

    def put(self, path: Path, text: str) -> None:
        """Write the text to PATH atomically, creating its folders."""
        path.parent.mkdir(parents=True, exist_ok=True)
        fd, tmp = tempfile.mkstemp(dir=str(path.parent), prefix=".tmp-", suffix=path.suffix)
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as handle:
                handle.write(text)
            os.replace(tmp, path)
        except OSError:
            try:
                os.unlink(tmp)
            except OSError:
                pass
            raise

    def project_folder_path(self, project_root: str) -> Path:
        """Return the folder of a project. It holds the commit folders and the folders of its files."""
        return self._root / project_folder(project_root)

    def commit_folder(self, project_root: str, commit: str) -> Path:
        """Return the folder of one commit of a project, which holds its store and its index."""
        if not _COMMIT_RE.fullmatch(commit):
            raise ValueError("not a commit id")
        return self.project_folder_path(project_root) / COMMITS_FOLDER / commit

    def commit_indexes(self, project_root: str) -> list[Path]:
        """Return the index files of every commit of a project."""
        folder = self.project_folder_path(project_root) / COMMITS_FOLDER
        if not folder.is_dir():
            return []
        return sorted(folder.glob("*/index.json"))

    def project_documents(self, project_root: str) -> list[Path]:
        """Return the explanation documents of a project, in path order.

        The commit folders (with their stores) are left out, and so are documents at the top of
        the project folder and temporary files.
        """
        folder = self.project_folder_path(project_root)
        if not folder.is_dir():
            return []
        found = []
        for path in folder.rglob(f"*{SUFFIX}"):
            relative = path.relative_to(folder).parts
            if len(relative) < 3 or relative[0] == COMMITS_FOLDER or path.name.startswith(".tmp-"):
                continue
            found.append(path)
        return sorted(found)

    def remove_version(self, project_root: str, file_relpath: str, blob: str) -> None:
        """Delete the folder of one content of a file, with its explanations and diagrams."""
        if not _BLOB_RE.fullmatch(blob):
            return
        try:
            shutil.rmtree(self.file_folder(project_root, file_relpath) / blob, ignore_errors=False)
        except FileNotFoundError:
            pass
        except OSError:
            log.warning("could not remove an old version of a file")

    def free_name_in(self, folder: Path, name: str) -> str:
        """Return NAME, or NAME-2, NAME-3 and so on, whichever no diagram in FOLDER uses."""
        candidate, number = name, 2
        while (folder / f"{candidate}{DIAGRAM_SUFFIX}").exists():
            candidate = f"{name}-{number}"
            number += 1
        return candidate

    def remove_diagram_in(self, folder: Path, file_name: str) -> None:
        """Delete one diagram file of FOLDER. A name that is not a diagram name is ignored."""
        if not _DIAGRAM_FILE.fullmatch(file_name):
            return
        try:
            (folder / file_name).unlink(missing_ok=True)
        except OSError:
            log.warning("could not remove diagram %s", file_name)

    def read_diagram_in(self, folder: Path, file_name: str) -> str | None:
        """Return the text of one diagram file of FOLDER, or None when there is no such file."""
        if not _DIAGRAM_FILE.fullmatch(file_name):
            return None
        return self._read(folder / file_name)

    def diagram_exists_in(self, folder: Path, file_name: str) -> bool:
        """Return True when FOLDER has the diagram file FILE_NAME."""
        return bool(_DIAGRAM_FILE.fullmatch(file_name)) and (folder / file_name).is_file()

    def count(self) -> int:
        if not self._root.exists():
            return 0
        return sum(1 for _ in self._root.rglob(f"*{SUFFIX}"))

    def clear(self) -> int:
        """Remove every explanation, diagram, index and old-layout entry, then the folders left empty."""
        if not self._root.exists():
            return 0
        removed = 0
        for pattern in (f"*{SUFFIX}", f"*{_LEGACY_SUFFIX}", f"*{DIAGRAM_SUFFIX}", f"*{_SOURCE_SUFFIX}"):
            for entry in self._root.rglob(pattern):
                try:
                    entry.unlink()
                    removed += 1
                except OSError:
                    log.warning("could not remove cache entry %s", entry.name)
        for directory, _dirs, _files in os.walk(self._root, topdown=False):
            if directory != str(self._root):
                try:
                    os.rmdir(directory)
                except OSError:
                    pass
        return removed

    @staticmethod
    def _read(path: Path) -> str | None:
        try:
            return path.read_text(encoding="utf-8")
        except FileNotFoundError:
            return None
        except (OSError, UnicodeDecodeError):
            log.warning("discarding unreadable cache entry %s", path.name)
            return None


def read_text(path: Path) -> str | None:
    """Return the text of PATH, or None when it is missing or cannot be read."""
    return ExplanationCache._read(path)


def _has_key(text: str, key: str) -> bool:
    """Return True when the document's header names KEY in full."""
    wanted = f"#+KEY: {key}"
    return any(line.strip() == wanted for line in text.splitlines()[:_KEY_LINE_LIMIT])
