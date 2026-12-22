"""The projects beside a project, and the answers saved for their changes.

A project's siblings are the git repositories in the folder it sits in, such as a front-end repository
beside a back-end one. Claude can read them (orchestrator._reading_folders). A question about the
project's change is also given what each sibling saved about its own changes at its current commit: the
Changed files list and the answers under it, from the sibling's store (engine/changed_store.py).

The stores are only read here, never written. A sibling with no store at its current commit adds no
saved answers, because a store is made only when its Changed files list is opened at that commit.
"""

from __future__ import annotations

from pathlib import Path

from engine import changed_store
from engine.cache import ExplanationCache
from engine.org import ChangedAnswer, Document, Question
from engine.versions import head_commit

# The text given to the model is kept short, as it is part of every question about the change.
MAX_CHARS_PER_PROJECT = 4000
MAX_CHARS_TOTAL = 12000
MAX_LISTED_FILES = 40

_RULE = (
    "Other projects sit beside this one, in {folder}. A box, caller or service in your answer that is named "
    "after one of them is that project, when the names match once case, spaces and hyphens are ignored: "
    '"Shop Web" is shop-web. Search that project with Grep and Read, as you search this one, and '
    "say in the answer what you found there. A project below that has saved answers about its changes, at its "
    "current commit, is listed with them. Those answers are a guide only: check them against the code before "
    "you rely on them."
)


def sibling_folder(project_root: Path) -> Path | None:
    """Return the folder the project sits in, where its siblings are, or None when it has none.

    The home folder and the root are left out: a project kept directly in the home folder would make
    every folder in it a sibling.
    """
    parent = Path(str(project_root)).resolve().parent
    if parent in (Path.home().resolve(), Path(parent.anchor)):
        return None
    return parent


def sibling_projects(project_root: Path) -> list[Path]:
    """Return the git repositories beside the project, in name order. The project itself is left out."""
    folder = sibling_folder(project_root)
    if folder is None:
        return []
    own = Path(str(project_root)).resolve()
    try:
        children = sorted(folder.iterdir())
    except OSError:
        return []
    return [
        child for child in children
        if not child.name.startswith(".") and child.is_dir() and (child / ".git").exists()
        and child.resolve() != own
    ]


def saved_answers(cache: ExplanationCache, project_root: Path) -> list[tuple[Path, str, Document]]:
    """Return the store at the current commit of each sibling that has one, with the sibling and its commit.

    A sibling that has never been explained has no folder in the cache, so git is not asked about it.
    """
    found: list[tuple[Path, str, Document]] = []
    for sibling in sibling_projects(project_root):
        root = str(sibling)
        if not cache.project_folder_path(root).is_dir():
            continue
        head = head_commit(root)
        store = changed_store.load(cache, root, head) if head else None
        if head is not None and store is not None:
            found.append((sibling, head, store))
    return found


def prompt_block(cache: ExplanationCache, project_root: Path) -> str:
    """Return the prompt text about the sibling projects, or "" when the project has none.

    The text ends with a newline when it is not empty, so the template can put a blank line after it.
    """
    siblings = sibling_projects(project_root)
    if not siblings:
        return ""
    parts = [_RULE.format(folder=siblings[0].parent)]
    saved = saved_answers(cache, project_root)
    if not saved:
        parts.append("None of these projects has saved answers at its current commit.")
    omitted: list[str] = []
    total = 0
    for sibling, head, store in saved:
        part = _project_text(sibling, head, store)
        if total + len(part) > MAX_CHARS_TOTAL:
            omitted.append(sibling.name)
            continue
        total += len(part)
        parts.append(part)
    if omitted:
        parts.append("Saved answers for " + ", ".join(omitted) + " are not shown: the prompt has no room for them.")
    return "\n\n".join(parts) + "\n"


def _project_text(sibling: Path, head: str, store: Document) -> str:
    lines = [f"{sibling.name}, at commit {head[:12]} ({sibling}):"]
    lines += _list_lines(store)
    if not store.changed_answers:
        lines.append("  No answers are saved about its changes.")
    for answer in store.changed_answers:
        lines += _answer_lines(answer)
    text = "\n".join(lines)
    if len(text) > MAX_CHARS_PER_PROJECT:
        text = text[:MAX_CHARS_PER_PROJECT].rstrip() + "\n  ... the rest of its saved answers is not shown."
    return text


def _list_lines(store: Document) -> list[str]:
    if store.changed_files is None:
        return ["  No changed files list is saved for this commit."]
    if not store.changed_files:
        return ["  Its changed files list is empty."]
    lines = [f"  Its changed files (compared with {store.changed_base or 'the main branch'}):"]
    lines += [f"  - {path}" for path in store.changed_files[:MAX_LISTED_FILES]]
    extra = len(store.changed_files) - MAX_LISTED_FILES
    if extra > 0:
        lines.append(f"  - ... and {extra} more")
    return lines


def _answer_lines(answer: ChangedAnswer) -> list[str]:
    lines = [f"  Question: {answer.question}"]
    lines += _labelled("Answer", answer.answer, "    ")
    for follow in answer.followups:
        lines += _question_lines(follow)
    return lines


def _question_lines(entry: Question) -> list[str]:
    lines = [f"    Follow-up question: {entry.question}"]
    lines += _labelled("Answer", entry.answer, "      ")
    return lines


def _labelled(label: str, text: str, indent: str) -> list[str]:
    """Return TEXT under LABEL, each line indented, so that a multi-line answer stays in its place."""
    body = text.strip().splitlines() or ["(no text)"]
    lines = [f"{indent}{label}: {body[0]}"]
    lines += [f"{indent}  {line}" if line.strip() else "" for line in body[1:]]
    return lines
