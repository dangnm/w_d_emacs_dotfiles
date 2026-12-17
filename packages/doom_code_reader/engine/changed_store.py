"""The Changed files list and the answers under it, kept once for each commit of a project.

The list and its answers describe a commit: the files that the branch changed at that commit, and
the questions asked about them. So they are kept in a store, the file ``changed_files.org`` in the
commit's folder (see engine/cache.py), with the diagrams of its answers beside it.

An explanation takes its list and answers from the store, and copies their diagrams into its own
folder, where its links find them. Every change to the list is written to the store first, and then
pulled into the explanation that made it. A saved explanation is pulled again whenever it is shown,
so the other explanations of the same commit show the store's list and answers too. Deleting an
answer also removes its copies from the other explanations at once.

An answer is identified by its CREATED time, its question and its heading (the diagram's title). A
copy keeps all three, though its file name may differ, so the heading is what matches it.
"""

from __future__ import annotations

import logging
import re
from dataclasses import replace
from pathlib import Path

from engine.cache import ExplanationCache
from engine.changed_files import ChangedFiles
from engine.diagrams import DIAGRAM_SUFFIX, linked_files
from engine.org import CHANGED_ANSWER_KIND, ChangedAnswer, Document, DocumentError
from engine.org import parse as parse_document
from engine.org import render as render_document
from engine.versions import indexed_files

log = logging.getLogger(__name__)

STORE_NAME = "changed_files.org"

AnswerKey = tuple[str, str, str]


def answer_key(answer: ChangedAnswer) -> AnswerKey:
    """Return what identifies an answer across the store and the explanations."""
    return answer.created_at, answer.question, answer.title


def store_dir(cache: ExplanationCache, project_root: str, head: str) -> Path:
    """Return the folder of the store of the commit HEAD."""
    return cache.commit_folder(project_root, head)


def store_path(cache: ExplanationCache, project_root: str, head: str) -> Path:
    return store_dir(cache, project_root, head) / STORE_NAME


def load(cache: ExplanationCache, project_root: str, head: str) -> Document | None:
    """Return the store of the commit HEAD, or None when there is none yet or it cannot be read."""
    try:
        text = store_path(cache, project_root, head).read_text(encoding="utf-8")
    except FileNotFoundError:
        return None
    except (OSError, UnicodeDecodeError):
        log.warning("could not read the changed files store")
        return None
    try:
        return parse_document(text)
    except DocumentError:
        log.warning("discarding an unreadable changed files store")
        return None


def save(cache: ExplanationCache, project_root: str, head: str, store: Document) -> None:
    cache.put(store_path(cache, project_root, head), render_document(store))


def needs_list(cache: ExplanationCache, project_root: str, head: str) -> bool:
    """Return True when the store of the commit HEAD has no list, so that git must work one out."""
    store = load(cache, project_root, head)
    return store is None or store.changed_files is None


def list_for(cache: ExplanationCache, project_root: str, head: str, found: ChangedFiles | None, *,
             refresh: bool) -> Document | None:
    """Return the store of the commit HEAD, with its list.

    The list is taken from FOUND, which git worked out, when the store has none, or when REFRESH.
    Return None when there is no list: the store has none, and git could not compare the branch.
    The store's answers are kept when its list is worked out again.
    """
    store = load(cache, project_root, head)
    if store is not None and store.changed_files is not None and not refresh:
        return store
    if found is None:
        return None
    if store is None:
        store = create(cache, project_root, head)
    store.changed_files = list(found.files)
    store.changed_base = found.base
    save(cache, project_root, head, store)
    return store


def create(cache: ExplanationCache, project_root: str, head: str) -> Document:
    """Return a store with no list yet, holding the answers of the commit's explanations.

    A store is made again when it is missing. The answers come from the explanations that were
    recorded at this commit, so none of them is lost.
    """
    store = Document(file="Changed files", project=project_root)
    folder = store_dir(cache, project_root, head)
    seen: set[AnswerKey] = set()
    for answer, source in gather(cache, project_root, head):
        key = answer_key(answer)
        if key in seen:
            continue
        seen.add(key)
        copy = adopt(cache, source, folder, answer)
        if copy is not None:
            store.changed_answers.append(copy)
    return store


def gather(cache: ExplanationCache, project_root: str, head: str) -> list[tuple[ChangedAnswer, Path]]:
    """Return the answers of the explanations recorded at the commit HEAD, each with its folder.

    The answers are in the order they were asked.
    """
    found: list[tuple[ChangedAnswer, Path]] = []
    for file_relpath, blob in indexed_files(cache, project_root, head).items():
        try:
            folder = cache.explanation_folder(project_root, file_relpath, blob)
        except ValueError:
            continue
        if not folder.is_dir():
            continue
        for path in sorted(folder.glob("*.org")):
            try:
                text = path.read_text(encoding="utf-8")
            except (OSError, UnicodeDecodeError):
                continue
            if CHANGED_ANSWER_KIND not in text:
                continue
            try:
                held = parse_document(text).changed_answers
            except DocumentError:
                log.warning("skipped an unreadable explanation while making the changed files store")
                continue
            found += [(answer, folder) for answer in held if answer.created_at]
    found.sort(key=lambda pair: pair[0].created_at)
    return found


def adopt(cache: ExplanationCache, source: Path, folder: Path, answer: ChangedAnswer) -> ChangedAnswer | None:
    """Return ANSWER as it is kept in FOLDER.

    The answer's diagram is copied from SOURCE under a name that no file in FOLDER uses, and the
    answer's link follows the name. Return None when the diagram is missing or cannot be copied.
    """
    if not answer.file:
        return replace(answer)
    text = cache.read_diagram_in(source, answer.file)
    if text is None:
        log.warning("left out an answer whose diagram %s is missing", answer.file)
        return None
    name = cache.free_name_in(folder, answer.file[:-len(DIAGRAM_SUFFIX)]) + DIAGRAM_SUFFIX
    try:
        cache.put(folder / name, text)
    except OSError:
        log.warning("could not copy the diagram %s", answer.file)
        return None
    return replace(answer, file=name, answer=_relink(answer.answer, answer.file, name))


def pull(cache: ExplanationCache, store_folder: Path, path: Path, doc: Document, store: Document) -> None:
    """Make DOC's list and answers those of the STORE, with their diagrams copied into PATH's folder.

    STORE_FOLDER is the folder of the store, where the diagrams of its answers are. A copy that DOC
    already has keeps its name, so a pull does not copy a diagram under a new one. Its text is
    brought up to the store's when the two differ, as a diagram changed in the store must show here
    too. The copies that the store no longer has are removed.
    """
    folder = path.parent
    held = {answer_key(answer): answer for answer in doc.changed_answers}
    kept: set[str] = set()
    answers: list[ChangedAnswer] = []
    for answer in store.changed_answers:
        mine = held.get(answer_key(answer))
        if answer.file and mine is not None and mine.file and cache.diagram_exists_in(folder, mine.file):
            _refresh_copy(cache, store_folder, answer.file, folder, mine.file)
            kept.add(mine.file)
            answers.append(replace(answer, file=mine.file,
                                   answer=_relink(answer.answer, answer.file, mine.file)))
            continue
        copy = adopt(cache, store_folder, folder, answer)
        if copy is not None:
            kept.add(copy.file)
            answers.append(copy)
    for old in doc.changed_answers:
        if old.file and old.file not in kept:
            cache.remove_diagram_in(folder, old.file)
    doc.changed_answers = answers
    doc.changed_files = list(store.changed_files) if store.changed_files is not None else None
    doc.changed_base = store.changed_base


def _refresh_copy(cache: ExplanationCache, source: Path, source_name: str, folder: Path, name: str) -> None:
    """Make the diagram NAME of FOLDER have the text of SOURCE_NAME in SOURCE, when they differ."""
    text = cache.read_diagram_in(source, source_name)
    if text is not None and cache.read_diagram_in(folder, name) != text:
        cache.put(folder / name, text)


def forget_from_store(cache: ExplanationCache, project_root: str, head: str, key: AnswerKey) -> bool:
    """Remove the answer with KEY from the store of the commit HEAD, with its diagram file when no
    answer links to it.

    Return False when there is no store.
    """
    store = load(cache, project_root, head)
    if store is None:
        return False
    before = render_document(store)
    for index, answer in enumerate(store.changed_answers):
        if answer_key(answer) == key:
            del store.changed_answers[index]
            break
    after = render_document(store)
    if after != before:
        folder = store_dir(cache, project_root, head)
        for name in linked_files(before) - linked_files(after):
            cache.remove_diagram_in(folder, name)
        save(cache, project_root, head, store)
    return True


def forget_in_others(cache: ExplanationCache, project_root: str, path: Path, key: AnswerKey) -> None:
    """Remove the answer with KEY from the project's explanations other than PATH.

    The diagram files that only the removed copy linked are removed with it.
    """
    for other in cache.project_documents(project_root):
        if other == path:
            continue
        try:
            text = other.read_text(encoding="utf-8")
        except (OSError, UnicodeDecodeError):
            continue
        if CHANGED_ANSWER_KIND not in text:
            continue
        try:
            document = parse_document(text)
        except DocumentError:
            continue
        index = next((i for i, held in enumerate(document.changed_answers) if answer_key(held) == key), None)
        if index is None:
            continue
        del document.changed_answers[index]
        after = render_document(document)
        cache.put(other, after)
        for name in linked_files(text) - linked_files(after):
            cache.remove_diagram_in(other.parent, name)


def _relink(text: str, old: str, new: str) -> str:
    """Point the diagram link in an answer's text from the file OLD to the file NEW."""
    if old == new:
        return text
    return re.sub(rf"\[\[file:{re.escape(old)}\]", f"[[file:{new}]", text)
