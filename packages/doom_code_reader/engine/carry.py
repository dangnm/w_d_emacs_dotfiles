"""Carry an explanation over to a new version of its file.

A new version keeps what the old explanation said about the code that did not change. Lines are
matched with difflib, so a line that moved is found at its new number. A section survives only when
all of its lines are unchanged and still in one block. Its questions and detail go with it, moved to
the new numbers. The lines that no surviving section covers are explained again, in small pieces.
"""

from __future__ import annotations

import difflib
import re
from dataclasses import replace
from pathlib import Path
from typing import Iterator

from engine.cache import ExplanationCache
from engine.diagrams import DIAGRAM_SUFFIX, linked_files
from engine.models.response import detail_fingerprint
from engine.org import Document, Section

# A carry is made only when the surviving sections cover at least this part of the file. Less than
# that is a new explanation, which is clearer than many small pieces.
MIN_CARRIED_FRACTION = 0.5
# The most pieces that are explained again. More than that is a new explanation.
MAX_GAP_CALLS = 6
# The longest piece of lines that is explained in one call.
GAP_CHUNK_LINES = 60


def line_map(old: list[str], new: list[str]) -> dict[int, int]:
    """Return the new line number of each old line that is the same in the new text (1-based)."""
    mapping: dict[int, int] = {}
    matcher = difflib.SequenceMatcher(None, old, new, autojunk=False)
    for tag, old_start, old_end, new_start, _new_end in matcher.get_opcodes():
        if tag == "equal":
            for offset in range(old_end - old_start):
                mapping[old_start + offset + 1] = new_start + offset + 1
    return mapping


def remap(doc: Document, old: list[str], new: list[str]) -> Document:
    """Return DOC with the sections that survive the change, at their new line numbers.

    The sections are the old document's. A section survives when every one of its lines is in the
    new text, in one block, in the same order.
    """
    mapping = line_map(old, new)
    kept: list[Section] = []
    for section in doc.sections:
        span = range(section.source_start, section.source_end + 1)
        if any(number not in mapping for number in span):
            continue
        shift = mapping[section.source_start] - section.source_start
        if any(mapping[number] != number + shift for number in span):
            continue
        kept.append(_moved(section, shift, new))
    return replace(doc, sections=kept)


def annotate(doc: Document, old: list[str], new: list[str]) -> Document:
    """Return DOC's sections at the new line numbers, for a full explanation to take what still applies.

    A full explanation of the new text replaces the sections, but it keeps the questions and detail that
    are still about the same lines. Each old section keeps the lines that are unchanged, at their new
    numbers. Its questions about the whole section are kept only when it keeps its place. A detail is
    kept only when every line of the section is unchanged, because a detail explanation is made from
    the section's lines as a whole.
    """
    mapping = line_map(old, new)
    sections: list[Section] = []
    for section in doc.sections:
        numbers = [number for number in range(section.source_start, section.source_end + 1) if number in mapping]
        if not numbers:
            continue
        first, last = mapping[numbers[0]], mapping[numbers[-1]]
        whole = len(numbers) == section.source_end - section.source_start + 1
        same_place = (first, last) == (section.source_start, section.source_end)
        # The fingerprints stay as they were asked: the carry compares them with the new text, so a line that
        # changed, or moved, no longer matches and its question or detail is left out.
        sections.append(replace(
            section,
            source_start=first,
            source_end=last,
            followups=list(section.followups) if same_place else [],
            detail=[replace(item, line=mapping[item.line]) for item in section.detail if item.line in mapping],
            detail_fingerprint=section.detail_fingerprint if whole and same_place else "",
            line_followups=[replace(entry, line=mapping[entry.line]) for entry in section.line_followups
                            if entry.line in mapping and entry.fingerprint],
        ))
    return replace(doc, sections=sections)


def _moved(section: Section, shift: int, new: list[str]) -> Section:
    """Return SECTION with every line number moved by SHIFT, and its fingerprints made for the new text."""
    start, end = section.source_start + shift, section.source_end + shift
    line_followups = []
    for entry in section.line_followups:
        if entry.line is None:
            continue
        number = entry.line + shift
        line_followups.append(replace(entry, line=number,
                                      fingerprint=detail_fingerprint(new, number, number)
                                      if entry.fingerprint else ""))
    return replace(
        section,
        source_start=start,
        source_end=end,
        followups=list(section.followups),
        detail=[replace(item, line=item.line + shift) for item in section.detail],
        detail_fingerprint=detail_fingerprint(new, start, end) if section.detail_fingerprint else "",
        line_followups=line_followups,
    )


def uncovered(sections: list[Section], total: int) -> list[tuple[int, int]]:
    """Return the runs of lines of a file of TOTAL lines that no section covers, as (start, end)."""
    covered = [False] * (total + 2)
    for section in sections:
        for number in range(max(1, section.source_start), min(total, section.source_end) + 1):
            covered[number] = True
    runs: list[tuple[int, int]] = []
    number = 1
    while number <= total:
        if covered[number]:
            number += 1
            continue
        start = number
        while number <= total and not covered[number]:
            number += 1
        runs.append((start, number - 1))
    return runs


def pieces(runs: list[tuple[int, int]]) -> list[tuple[int, int]]:
    """Cut the uncovered runs into pieces of at most ``GAP_CHUNK_LINES`` lines."""
    found: list[tuple[int, int]] = []
    for start, end in runs:
        for first in range(start, end + 1, GAP_CHUNK_LINES):
            found.append((first, min(end, first + GAP_CHUNK_LINES - 1)))
    return found


def worth_carrying(sections: list[Section], total: int, gaps: list[tuple[int, int]]) -> bool:
    """Return True when carrying over is cheaper and clearer than a new explanation."""
    if total <= 0 or not sections or len(gaps) > MAX_GAP_CALLS:
        return False
    covered = sum(section.source_end - section.source_start + 1 for section in sections)
    return covered >= MIN_CARRIED_FRACTION * total


def _texts(doc: Document) -> Iterator[str]:
    for section in doc.sections:
        yield section.explanation
        for entry in [*section.followups, *section.line_followups]:
            yield entry.answer
        for item in section.detail:
            yield item.explanation


def relink(doc: Document, names: dict[str, str]) -> None:
    """Point the diagram links of DOC from the old file names to the new ones, in place."""
    if not names:
        return
    for section in doc.sections:
        section.explanation = _relink_text(section.explanation, names)
        for entry in [*section.followups, *section.line_followups]:
            entry.answer = _relink_text(entry.answer, names)
        for item in section.detail:
            item.explanation = _relink_text(item.explanation, names)


def _relink_text(text: str, names: dict[str, str]) -> str:
    for old, new in names.items():
        text = re.sub(rf"\[\[file:{re.escape(old)}\]", f"[[file:{new}]", text)
    return text


def copy_diagrams(cache: ExplanationCache, source: Path, target: Path, doc: Document) -> None:
    """Copy the diagram files that DOC links to from SOURCE to TARGET, in place of their links.

    A name that TARGET already uses gets a free one, and the links are changed to match. A link
    whose file is missing in SOURCE is left as it is.
    """
    if source == target:
        return
    names: set[str] = set()
    for text in _texts(doc):
        names |= linked_files(text)
    renamed: dict[str, str] = {}
    for name in sorted(names):
        text = cache.read_diagram_in(source, name)
        if text is None:
            continue
        new_name = name
        if cache.diagram_exists_in(target, name):
            new_name = cache.free_name_in(target, name[:-len(DIAGRAM_SUFFIX)]) + DIAGRAM_SUFFIX
            renamed[name] = new_name
        cache.put(target / new_name, text)
    relink(doc, renamed)
