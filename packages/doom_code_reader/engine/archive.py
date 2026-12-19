"""Export and import of the saved explanations of one project, as a zip archive.

An archive holds the project's folder in the cache: its explanation documents, their diagrams and the text
each whole-file explanation was made from, the Changed files stores and commit indexes, and the version
lists. Paths inside the archive are relative to that folder, so they mean the same on any machine. A
manifest at the top says what the archive is.

Import writes into the folder of the project it is imported into. That folder's name holds a hash of the
project's root, so it is computed from the destination root. Each explanation document is rewritten for
that root:

- its ``#+PROJECT:`` line is set to the destination root;
- when the document records the inputs of its key (``#+KEY_PARTS:``, see engine/orchestrator.py), the key
  is rebuilt from them with the destination root, and the file is renamed to the new key. A document
  without those inputs keeps its key and its name.

Nothing that exists already is overwritten. Explanations and diagrams that the project has are left alone,
and a diagram whose name is taken by different text is kept under a new name, with the links to it
changed to match. The commit indexes, version lists and Changed files stores are merged.

The engine is the only writer of explanation files, so the import runs here and not in Emacs.
"""

from __future__ import annotations

import json
import logging
import os
import re
import tempfile
import zipfile
import zlib
from dataclasses import dataclass, field, replace
from datetime import datetime
from pathlib import Path, PurePosixPath
from typing import Any

from engine.cache import COMMITS_FOLDER, ExplanationCache, make_key
from engine.changed_store import STORE_NAME, answer_key
from engine.config import ENGINE_VERSION
from engine.diagrams import DIAGRAM_SUFFIX, linked_files
from engine.org import Document, DocumentError
from engine.org import parse as parse_document
from engine.org import render as render_document
from engine.versions import INDEX_NAME, SOURCE_NAME, VERSIONS_NAME

log = logging.getLogger(__name__)

FORMAT = "code-reader-cache"
FORMAT_VERSION = 1
MANIFEST = "manifest.json"
CACHE_PREFIX = "cache/"
# Limits on what an import reads. An export stays under them for any explanation the engine writes.
MAX_MEMBER_BYTES = 64 * 1024 * 1024
MAX_TOTAL_BYTES = 512 * 1024 * 1024
MAX_MEMBERS = 50_000
WARNING_LIMIT = 20

_HEX40 = re.compile(r"[0-9a-f]{40}")
_HEX64 = re.compile(r"[0-9a-f]{64}")
_EXPLANATION_NAME = re.compile(r"(?:whole-file|lines-\d+-\d+)-[A-Za-z0-9._-]+-[0-9a-f]{8}\.org")
_DIAGRAM_NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9-]*(?:\.previous)?\.mmd")
_DRIVE = re.compile(r"[A-Za-z]:")


class ArchiveError(Exception):
    """The file is not an archive this module wrote, or it holds something unsafe."""


@dataclass
class ExportResult:
    explanations: int = 0
    diagrams: int = 0
    files: int = 0
    written: bool = False


@dataclass
class ImportResult:
    explanations: int = 0  # explanation documents newly added
    present: int = 0  # explanation documents the project already had, left alone
    skipped: int = 0  # explanation documents that could not be imported
    keys_rebuilt: int = 0  # new documents whose key was rebuilt for this project
    keys_kept: int = 0  # new documents that keep the key they were saved with
    diagrams: int = 0  # diagram files written
    answers: int = 0  # Changed files answers added to a store
    warnings: list[str] = field(default_factory=list)


# -- names -------------------------------------------------------------------

def _safe_parts(parts: tuple[str, ...]) -> bool:
    return all(part not in ("", ".", "..") and "\\" not in part and "\x00" not in part for part in parts)


def _kind(rel: PurePosixPath) -> str | None:
    """Return what a file is, for a path relative to the project's folder in the cache, or None.

    The kinds are ``document`` (an explanation), ``diagram``, ``source`` (the text of a whole-file
    explanation), ``commit`` (a file of a commit folder), and ``versions`` (a file's version list).
    """
    parts = rel.parts
    if not parts or not _safe_parts(parts):
        return None
    name = parts[-1]
    if len(parts) == 3 and parts[0] == COMMITS_FOLDER and _HEX40.fullmatch(parts[1]):
        if name in (STORE_NAME, INDEX_NAME) or _DIAGRAM_NAME.fullmatch(name):
            return "commit"
        return None
    if len(parts) >= 2 and name == VERSIONS_NAME:
        return "versions"
    if len(parts) >= 3 and _HEX40.fullmatch(parts[-2]):
        if name == SOURCE_NAME:
            return "source"
        if _EXPLANATION_NAME.fullmatch(name):
            return "document"
        if _DIAGRAM_NAME.fullmatch(name):
            return "diagram"
    return None


def _safe_archive_name(name: str) -> bool:
    if not name or name.startswith("/") or "\\" in name or "\x00" in name or _DRIVE.match(name):
        return False
    return all(part not in ("", ".", "..") for part in name.split("/"))


def _safe_relpath(text: object) -> bool:
    return isinstance(text, str) and bool(text) and _safe_parts(tuple(PurePosixPath(text).parts)) \
        and not text.startswith("/")


# -- export ------------------------------------------------------------------

def export_project(cache: ExplanationCache, project_root: str, path: Path, *, when: datetime) -> ExportResult:
    """Write the saved explanations of PROJECT_ROOT to the zip file PATH.

    The file is written only when there is something to save. Otherwise nothing is written, and the
    result says so. The file is replaced in one step, so an interrupted export leaves no partial archive.
    """
    folder = cache.project_folder_path(project_root)
    result = ExportResult()
    members: list[tuple[str, bytes]] = []
    if folder.is_dir():
        for item in sorted(folder.rglob("*")):
            if item.is_symlink() or not item.is_file():
                continue
            rel = PurePosixPath(*item.relative_to(folder).parts)
            kind = _kind(rel)
            if kind is None:
                continue
            members.append((CACHE_PREFIX + rel.as_posix(), item.read_bytes()))
            if kind == "document":
                result.explanations += 1
            elif rel.name.endswith(DIAGRAM_SUFFIX) and kind in ("diagram", "commit"):
                result.diagrams += 1
    result.files = len(members)
    if not members:
        return result
    manifest = {
        "format": FORMAT,
        "version": FORMAT_VERSION,
        "engine_version": ENGINE_VERSION,
        "project": os.path.basename(project_root.rstrip("/")),
        "source_root": project_root,
        "exported_at": when.isoformat(timespec="seconds"),
        "explanations": result.explanations,
        "diagrams": result.diagrams,
        "files": result.files,
    }
    _write_zip(path, manifest, members)
    result.written = True
    return result


def _write_zip(path: Path, manifest: dict[str, Any], members: list[tuple[str, bytes]]) -> None:
    fd, tmp = tempfile.mkstemp(dir=str(path.parent), prefix=".code-reader-export-", suffix=".tmp")
    try:
        with os.fdopen(fd, "wb") as raw:
            with zipfile.ZipFile(raw, "w", compression=zipfile.ZIP_DEFLATED) as archive:
                archive.writestr(MANIFEST, json.dumps(manifest, indent=2, sort_keys=True) + "\n")
                for name, data in members:
                    archive.writestr(name, data)
        os.chmod(tmp, 0o644)
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


# -- reading an archive ------------------------------------------------------

def _read_archive(path: Path) -> tuple[dict[PurePosixPath, tuple[str, bytes]], int, dict[str, Any]]:
    """Return the cache entries of the archive, as relative path to (kind, bytes), and how many were ignored.

    Raises ArchiveError for anything that is not a code reader archive, or that is unsafe: an absolute
    or parent-relative name, a link, a duplicate, or an entry or total that is too large.
    """
    try:
        archive = zipfile.ZipFile(path)
    except (zipfile.BadZipFile, OSError) as exc:
        raise ArchiveError("this file is not a zip archive") from exc
    with archive:
        infos = archive.infolist()
        names = {info.filename for info in infos}
        if MANIFEST not in names:
            raise ArchiveError("this zip has no code reader manifest, so it is not an explanation archive")
        manifest = _check_manifest(archive, MANIFEST)
        if len(infos) > MAX_MEMBERS:
            raise ArchiveError("this archive has too many entries")
        entries: dict[PurePosixPath, tuple[str, bytes]] = {}
        ignored = 0
        total = 0
        seen: set[str] = set()
        for info in infos:
            name = info.filename
            if name.endswith("/"):
                continue
            if not _safe_archive_name(name):
                raise ArchiveError(f"an entry has an unsafe name: {name!r}")
            if (info.external_attr >> 16) & 0o170000 == 0o120000:
                raise ArchiveError(f"an entry is a link, which is not allowed: {name!r}")
            if name in seen:
                raise ArchiveError(f"an entry appears twice: {name!r}")
            seen.add(name)
            if name == MANIFEST:
                continue
            if not name.startswith(CACHE_PREFIX):
                ignored += 1
                continue
            rel = PurePosixPath(name[len(CACHE_PREFIX):])
            kind = _kind(rel)
            if kind is None:
                ignored += 1
                continue
            if info.file_size > MAX_MEMBER_BYTES:
                raise ArchiveError(f"an entry is too large: {name!r}")
            total += info.file_size
            if total > MAX_TOTAL_BYTES:
                raise ArchiveError("the archive is too large")
            try:
                data = archive.read(info)
            except (zipfile.BadZipFile, zlib.error, RuntimeError, EOFError, OSError) as exc:
                raise ArchiveError(f"an entry cannot be read: {name!r}") from exc
            entries[rel] = (kind, data)
    return entries, ignored, manifest


def _check_manifest(archive: zipfile.ZipFile, name: str) -> dict[str, Any]:
    try:
        manifest = json.loads(archive.read(name).decode("utf-8"))
    except (ValueError, UnicodeDecodeError, zipfile.BadZipFile, zlib.error, RuntimeError, OSError) as exc:
        raise ArchiveError("the manifest cannot be read") from exc
    if not isinstance(manifest, dict) or manifest.get("format") != FORMAT:
        raise ArchiveError("this zip is not a code reader explanation archive")
    if manifest.get("version") != FORMAT_VERSION:
        raise ArchiveError(f"this archive is version {manifest.get('version')!r}; this engine reads version {FORMAT_VERSION}")
    return manifest


# -- import ------------------------------------------------------------------

class _Plan:
    """The files an import will write, in the order it writes them. Nothing is written until all are planned."""

    def __init__(self) -> None:
        self.writes: dict[Path, str] = {}

    def add(self, path: Path, text: str) -> None:
        self.writes[path] = text

    def has(self, path: Path) -> bool:
        return path in self.writes or path.exists()

    def text_of(self, path: Path) -> str | None:
        """Return the text that PATH will have: the planned text, else the text on disk, else None."""
        if path in self.writes:
            return self.writes[path]
        try:
            return path.read_text(encoding="utf-8")
        except FileNotFoundError:
            return None
        except (OSError, UnicodeDecodeError):
            return None


@dataclass
class _Folder:
    """The diagrams and source text of one content of one file, from the archive."""

    diagrams: dict[str, str] = field(default_factory=dict)
    source: str | None = None


@dataclass
class _Commit:
    """The files of one commit folder, from the archive."""

    store: str | None = None
    index: str | None = None
    diagrams: dict[str, str] = field(default_factory=dict)


def import_project(cache: ExplanationCache, project_root: str, path: Path) -> ImportResult:
    """Add the explanations of the archive PATH to PROJECT_ROOT's saved explanations.

    The archive is read and checked in full before anything is written. Writes are then made one at a
    time, so a failure part-way leaves what was written, and a second import adds only what is still missing.
    """
    entries, ignored, manifest = _read_archive(path)
    result = ImportResult()
    if ignored:
        _warn(result, f"left out {ignored} entries that are not saved explanations")
    old_roots = _old_roots(entries, manifest, project_root)
    plan = _Plan()
    documents: list[tuple[str, str, str, str]] = []
    folders: dict[tuple[str, str], _Folder] = {}
    commits: dict[str, _Commit] = {}
    versions: dict[str, str] = {}
    for rel, (kind, data) in sorted(entries.items()):
        parts = rel.parts
        text = _decode(data)
        if text is None:
            _warn(result, f"left out {rel.as_posix()}: it is not UTF-8 text")
            if kind == "document":
                result.skipped += 1
            continue
        if kind in ("document", "diagram", "commit"):
            # The text names files by their absolute paths, so it is pointed at this project's root.
            text = _rebase(text, old_roots, project_root)
        file_part = PurePosixPath(*parts[:-2]).as_posix() if len(parts) >= 3 else ""
        if kind == "document":
            documents.append((file_part, parts[-2], parts[-1], text))
        elif kind == "diagram":
            _folder(folders, file_part, parts[-2]).diagrams[parts[-1]] = text
        elif kind == "source":
            _folder(folders, file_part, parts[-2]).source = text
        elif kind == "commit":
            commit = commits.setdefault(parts[1], _Commit())
            if parts[-1] == STORE_NAME:
                commit.store = text
            elif parts[-1] == INDEX_NAME:
                commit.index = text
            else:
                commit.diagrams[parts[-1]] = text
        elif kind == "versions":
            versions[PurePosixPath(*parts[:-1]).as_posix()] = text

    for file_part, blob, name, text in documents:
        _import_document(cache, project_root, file_part, blob, name, text,
                         folders.get((file_part, blob), _Folder()), plan, result)

    for sha, commit in sorted(commits.items()):
        _import_commit(cache, project_root, sha, commit, plan, result)

    for file_part, text in sorted(versions.items()):
        _merge_versions(cache, project_root, file_part, text, plan, result)

    # Diagrams and source texts that no imported explanation links to are added where they are not yet.
    for (file_part, blob), folder in sorted(folders.items()):
        target = cache.explanation_folder(project_root, file_part, blob)
        for name, text in sorted(folder.diagrams.items()):
            if not plan.has(target / name):
                plan.add(target / name, text)
        if folder.source is not None and not plan.has(target / SOURCE_NAME):
            plan.add(target / SOURCE_NAME, folder.source)

    for target, text in plan.writes.items():
        cache.put(target, text)
    result.diagrams = sum(1 for target in plan.writes if target.name.endswith(DIAGRAM_SUFFIX))
    return result


def _import_document(cache: ExplanationCache, root: str, file_part: str, blob: str, name: str, text: str,
                     source: _Folder, plan: _Plan, result: ImportResult) -> None:
    """Plan the import of one explanation document, with the diagrams it links to."""
    try:
        doc = parse_document(text)
    except DocumentError:
        _warn(result, f"left out {file_part}: it is not a readable explanation")
        result.skipped += 1
        return
    if doc.file != file_part or (doc.blob and doc.blob != blob):
        _warn(result, f"left out {file_part}: it does not match its folder")
        result.skipped += 1
        return
    if not _HEX64.fullmatch(doc.key or "") or name[-12:-4] != doc.key[:8]:
        _warn(result, f"left out {file_part}: its key does not match its file name")
        result.skipped += 1
        return
    rebuilt = _rebuild_key(doc, root)
    new_name = name if rebuilt is None else name[:-12] + f"{rebuilt[0][:8]}.org"
    target = cache.explanation_folder(root, file_part, blob) / new_name
    if plan.has(target):
        result.present += 1
        return
    if rebuilt is None:
        text = _set_header(text, {"PROJECT": root})
        result.keys_kept += 1
    else:
        new_key, new_parts = rebuilt
        text = _set_header(text, {"PROJECT": root, "KEY": new_key,
                                  "KEY_PARTS": json.dumps(new_parts, sort_keys=True, ensure_ascii=False,
                                                          separators=(",", ":"))})
        result.keys_rebuilt += 1
    text = _place_linked(text, source.diagrams, target.parent, plan, result)
    plan.add(target, text)
    result.explanations += 1


def _rebuild_key(doc: Document, root: str) -> tuple[str, dict[str, Any]] | None:
    """Return the key and key inputs that DOC has for ROOT, or None when they cannot be rebuilt.

    The stored inputs must give the stored key, so a document whose inputs were edited is not rebuilt.
    """
    parts = doc.key_parts
    if not parts or not doc.key:
        return None
    if make_key(parts) != doc.key:
        return None
    new_parts = {**parts, "project_root": root}
    return make_key(new_parts), new_parts


def _place_linked(text: str, diagrams: dict[str, str], folder: Path, plan: _Plan, result: ImportResult) -> str:
    """Plan the diagrams that TEXT links to, in FOLDER, and return TEXT with the names they end up with.

    A diagram name that the folder already uses for different text is given a new name, and the link in
    TEXT is changed to it.
    """
    for name in sorted(linked_files(text)):
        source = diagrams.get(name)
        if source is None:
            _warn(result, f"an explanation links to {name}, which is not in the archive")
            continue
        target = folder / name
        current = plan.text_of(target)
        if current is None:
            plan.add(target, source)
            continue
        if current == source:
            continue
        new_name = _free_name(folder, name[:-len(DIAGRAM_SUFFIX)], plan) + DIAGRAM_SUFFIX
        plan.add(folder / new_name, source)
        text = _relink(text, name, new_name)
    return text


def _import_commit(cache: ExplanationCache, root: str, sha: str, commit: _Commit, plan: _Plan,
                   result: ImportResult) -> None:
    folder = cache.commit_folder(root, sha)
    if commit.store is not None:
        _import_store(folder, root, commit, plan, result)
    if commit.index is not None:
        _merge_index(folder, root, sha, commit.index, plan, result)
    for name, text in sorted(commit.diagrams.items()):
        if not plan.has(folder / name):
            plan.add(folder / name, text)


def _import_store(folder: Path, root: str, commit: _Commit, plan: _Plan, result: ImportResult) -> None:
    """Plan the Changed files store of one commit: a new store, or the answers the project lacks added to its own."""
    incoming_text = _set_header(commit.store or "", {"PROJECT": root})
    try:
        incoming = parse_document(incoming_text)
    except DocumentError:
        _warn(result, "left out a Changed files store that is not readable")
        return
    target = folder / STORE_NAME
    current_text = plan.text_of(target)
    if current_text is None:
        plan.add(target, _place_linked(incoming_text, commit.diagrams, folder, plan, result))
        result.answers += len(incoming.changed_answers)
        return
    try:
        current = parse_document(current_text)
    except DocumentError:
        _warn(result, "kept the Changed files store that is already here, as it is not readable")
        return
    if current.changed_files is None and incoming.changed_files is None:
        # Answers are written only under the list, so a store without one cannot take them.
        if incoming.changed_answers:
            _warn(result, "left out the answers of a Changed files store that has no list")
        return
    held = {answer_key(answer) for answer in current.changed_answers}
    added = 0
    for answer in incoming.changed_answers:
        if answer_key(answer) in held:
            continue
        copy = answer
        if answer.file:
            if not _DIAGRAM_NAME.fullmatch(answer.file) or answer.file not in commit.diagrams:
                _warn(result, f"left out a Changed files answer whose diagram {answer.file} is not in the archive")
                continue
            new_name = _free_name(folder, answer.file[:-len(DIAGRAM_SUFFIX)], plan) + DIAGRAM_SUFFIX
            plan.add(folder / new_name, commit.diagrams[answer.file])
            copy = replace(answer, file=new_name, answer=_relink(answer.answer, answer.file, new_name))
        current.changed_answers.append(copy)
        held.add(answer_key(answer))
        added += 1
    list_added = current.changed_files is None and incoming.changed_files is not None
    if list_added:
        current.changed_files = list(incoming.changed_files)
        current.changed_base = incoming.changed_base
    if added or list_added:
        current.changed_answers.sort(key=lambda answer: answer.created_at)
        current.project = root
        plan.add(target, render_document(current))
        result.answers += added


def _merge_index(folder: Path, root: str, sha: str, text: str, plan: _Plan, result: ImportResult) -> None:
    """Plan the commit index with the files the project does not yet list for this commit."""
    incoming = _index_files(text)
    if incoming is None:
        _warn(result, f"left out the commit index of {sha[:8]}: it is not readable")
        return
    target = folder / INDEX_NAME
    existing = plan.text_of(target)
    current: dict[str, str] = {}
    if existing is not None:
        parsed = _index_files(existing)
        if parsed is None:
            _warn(result, f"kept the commit index of {sha[:8]} that is already here, as it is not readable")
            return
        current = parsed
    merged = dict(current)
    for path, blob in incoming.items():
        merged.setdefault(path, blob)
    if existing is not None and merged == current:
        return
    plan.add(target, json.dumps({"commit": sha, "files": merged}, indent=2, sort_keys=True) + "\n")


def _index_files(text: str) -> dict[str, str] | None:
    try:
        data = json.loads(text)
    except ValueError:
        return None
    files = data.get("files") if isinstance(data, dict) else None
    if not isinstance(files, dict):
        return None
    return {path: blob for path, blob in files.items()
            if _safe_relpath(path) and isinstance(blob, str) and _HEX40.fullmatch(blob)}


def _merge_versions(cache: ExplanationCache, root: str, file_part: str, text: str, plan: _Plan,
                    result: ImportResult) -> None:
    """Plan the version list of one file: the working copies the project does not yet list, then its own."""
    incoming = _working(text)
    if incoming is None:
        _warn(result, f"left out the version list of {file_part}: it is not readable")
        return
    target = cache.file_folder(root, file_part) / VERSIONS_NAME
    existing = plan.text_of(target)
    current: list[str] = []
    if existing is not None:
        parsed = _working(existing)
        if parsed is None:
            _warn(result, f"kept the version list of {file_part} that is already here, as it is not readable")
            return
        current = parsed
    merged = [blob for blob in incoming if blob not in current] + current
    if existing is not None and merged == current:
        return
    plan.add(target, json.dumps({"working": merged}, indent=2) + "\n")


def _working(text: str) -> list[str] | None:
    try:
        data = json.loads(text)
    except ValueError:
        return None
    listed = data.get("working") if isinstance(data, dict) else None
    if not isinstance(listed, list):
        return None
    return [blob for blob in listed if isinstance(blob, str) and _HEX40.fullmatch(blob)]


def _folder(folders: dict[tuple[str, str], _Folder], file_part: str, blob: str) -> _Folder:
    return folders.setdefault((file_part, blob), _Folder())


def _free_name(folder: Path, stem: str, plan: _Plan) -> str:
    """Return STEM, or STEM-2, STEM-3 and so on, for which FOLDER has no diagram and the plan writes none."""
    candidate, number = stem, 2
    while plan.has(folder / f"{candidate}{DIAGRAM_SUFFIX}"):
        candidate = f"{stem}-{number}"
        number += 1
    return candidate


def _relink(text: str, old: str, new: str) -> str:
    """Point the diagram links in TEXT from the file OLD to the file NEW."""
    if old == new:
        return text
    return re.sub(rf"\[\[file:{re.escape(old)}\]", f"[[file:{new}]", text)


def _set_header(text: str, values: dict[str, str]) -> str:
    """Return TEXT with the header keywords in VALUES set to their values.

    The header is the lines before the first heading. A keyword that the header lacks is added after
    ``#+TITLE:``, which every explanation has.
    """
    lines = text.split("\n")
    found: set[str] = set()
    for index, line in enumerate(lines):
        if line.startswith("* "):
            break
        for keyword, value in values.items():
            prefix = f"#+{keyword}:"
            if line.startswith(prefix):
                lines[index] = f"{prefix} {value}"
                found.add(keyword)
                break
    missing = [f"#+{keyword}: {value}" for keyword, value in values.items() if keyword not in found]
    if missing:
        at = 1 if lines and lines[0].startswith("#+TITLE:") else 0
        lines[at:at] = missing
    return "\n".join(lines)


def _header_project(text: str) -> str | None:
    """Return the project root named by a ``#+PROJECT:`` line of the header, or None."""
    for line in text.split("\n")[:20]:
        if line.startswith("* "):
            break
        if line.startswith("#+PROJECT:"):
            return line[len("#+PROJECT:"):].strip() or None
    return None


def _old_roots(entries: dict[PurePosixPath, tuple[str, bytes]], manifest: dict[str, Any],
               root: str) -> list[str]:
    """Return the project roots that the archive's files name, other than ROOT, longest first.

    Those are the root the archive was exported from, and any root that a document or a store recorded,
    in case the project was moved before it was exported.
    """
    roots: set[str] = set()
    source = manifest.get("source_root")
    if isinstance(source, str) and os.path.isabs(source):
        roots.add(source.rstrip("/") or "/")
    for kind, data in entries.values():
        if kind in ("document", "commit"):
            text = _decode(data)
            found = _header_project(text) if text is not None else None
            if found:
                roots.add(found.rstrip("/") or "/")
    roots.discard(root)
    return sorted(roots, key=len, reverse=True)


def _rebase(text: str, old_roots: list[str], root: str) -> str:
    """Return TEXT with each of OLD_ROOTS replaced by ROOT, in its body lines.

    A root matches only as a whole path: ``/a/proj`` does not match ``/a/proj-2``. The header lines
    (``#+``) are left alone, because they hold the keys and the root they were made for.
    """
    if not old_roots:
        return text
    patterns = [re.compile(re.escape(old) + r"(?![A-Za-z0-9_.\-])") for old in old_roots]
    lines = []
    for line in text.split("\n"):
        if not line.startswith("#+"):
            for pattern in patterns:
                line = pattern.sub(lambda _match: root, line)
        lines.append(line)
    return "\n".join(lines)


def _decode(data: bytes) -> str | None:
    try:
        return data.decode("utf-8")
    except UnicodeDecodeError:
        return None


def _warn(result: ImportResult, message: str) -> None:
    if len(result.warnings) < WARNING_LIMIT:
        result.warnings.append(message)
    log.info("import: %s", message)
