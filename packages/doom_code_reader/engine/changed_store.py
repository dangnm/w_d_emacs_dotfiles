"""The Changed files list and the answers under it, kept once for each project.

The list and its answers are the same whichever file was explained, so they are kept in a store:
the file ``changed_files.org`` in the project's folder, beside the folders of its explanations.
The diagrams of the store's answers sit beside it.

An explanation takes its list and answers from the store, and copies their diagrams into its own
folder, where its links find them. A question or a diagram is written to the store first, and then
copied out to the explanation that asked. The other explanations take the store's answers the next
time their list is worked out (a new explanation, a full refresh, D or s). Deleting an answer also
removes its copies from the other explanations at once.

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

log = logging.getLogger(__name__)

STORE_NAME = "changed_files.org"

AnswerKey = tuple[str, str, str]


def answer_key(answer: ChangedAnswer) -> AnswerKey:
    """Return what identifies an answer across the store and the explanations."""
    return answer.created_at, answer.question, answer.title


def store_path(cache: ExplanationCache, project_root: str) -> Path:
    return cache.project_folder_path(project_root) / STORE_NAME


def load(cache: ExplanationCache, project_root: str) -> Document | None:
    """Return the project's store, or None when there is none yet or it cannot be read."""
    try:
        text = store_path(cache, project_root).read_text(encoding="utf-8")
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


def save(cache: ExplanationCache, project_root: str, store: Document) -> None:
    cache.put(store_path(cache, project_root), render_document(store))


def needs_list(cache: ExplanationCache, project_root: str) -> bool:
    """Return True when the store has no list, so that git must work one out."""
    store = load(cache, project_root)
    return store is None or store.changed_files is None


def list_for(cache: ExplanationCache, project_root: str, found: ChangedFiles | None, *,
             refresh: bool) -> Document | None:
    """Return the store with its list.

    The list is taken from FOUND, which git worked out, when the store has none, or when REFRESH.
    Return None when there is no list: the store has none, and git could not compare the branch.
    The store's answers are kept when its list is worked out again.
    """
    store = load(cache, project_root)
    if store is not None and store.changed_files is not None and not refresh:
        return store
    if found is None:
        return None
    if store is None:
        store = create(cache, project_root)
    store.changed_files = list(found.files)
    store.changed_base = found.base
    save(cache, project_root, store)
    return store


def create(cache: ExplanationCache, project_root: str) -> Document:
    """Return a store with no list yet, holding the answers that the explanations already have.

    A store is made again when it is missing, so the answers the explanations hold are gathered
    into it, and none is lost.
    """
    store = Document(file="Changed files", project=project_root)
    folder = cache.project_folder_path(project_root)
    seen: set[AnswerKey] = set()
    for answer, source in gather(cache, project_root):
        key = answer_key(answer)
        if key in seen:
            continue
        seen.add(key)
        copy = adopt(cache, source, folder, answer)
        if copy is not None:
            store.changed_answers.append(copy)
    return store


def gather(cache: ExplanationCache, project_root: str) -> list[tuple[ChangedAnswer, Path]]:
    """Return the answers that the project's explanations hold, each with the folder of its diagram.

    The answers are in the order they were asked.
    """
    found: list[tuple[ChangedAnswer, Path]] = []
    for path in cache.project_documents(project_root):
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
        found += [(answer, path.parent) for answer in held if answer.created_at]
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


def pull(cache: ExplanationCache, project_root: str, path: Path, doc: Document, store: Document) -> None:
    """Make DOC's list and answers those of the store, with their diagrams copied into PATH's folder.

    A copy that DOC already has is kept under its name, so a pull does not copy a diagram again.
    The copies that the store no longer has are removed.
    """
    folder = path.parent
    store_folder = cache.project_folder_path(project_root)
    held = {answer_key(answer): answer for answer in doc.changed_answers}
    kept: set[str] = set()
    answers: list[ChangedAnswer] = []
    for answer in store.changed_answers:
        mine = held.get(answer_key(answer))
        if answer.file and mine is not None and mine.file and cache.diagram_exists_in(folder, mine.file):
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


def forget_from_store(cache: ExplanationCache, project_root: str, key: AnswerKey) -> bool:
    """Remove the answer with KEY from the store, with its diagram file when no answer links to it.

    Return False when there is no store.
    """
    store = load(cache, project_root)
    if store is None:
        return False
    before = render_document(store)
    for index, answer in enumerate(store.changed_answers):
        if answer_key(answer) == key:
            del store.changed_answers[index]
            break
    after = render_document(store)
    if after != before:
        folder = cache.project_folder_path(project_root)
        for name in linked_files(before) - linked_files(after):
            cache.remove_diagram_in(folder, name)
        save(cache, project_root, store)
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
