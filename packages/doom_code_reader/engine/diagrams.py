"""Mermaid diagrams that an answer can refer to.

A follow-up answer may come with diagrams. Each one is validated here, written as
a Mermaid source file beside the explanation document (see :mod:`engine.cache`),
and the answer links to it with an Org file link::

    Diagram: [[file:checkoutUrl-sequence.mmd][Sequence diagram of checkoutUrl]]

The document holds the link and never the diagram text. The Emacs client renders
the file when the reader asks for it. Claude never writes these files: it returns
the Mermaid source in its answer, and the engine stores it.
"""

from __future__ import annotations

import logging
import re
from dataclasses import dataclass
from typing import Any

log = logging.getLogger(__name__)

DIAGRAM_SUFFIX = ".mmd"
MAX_DIAGRAMS = 3
MAX_DIAGRAM_CHARS = 20000
MAX_TITLE_CHARS = 120
MAX_NAME_CHARS = 40
DEFAULT_NAME = "diagram"

# The first word of a Mermaid diagram (its type). A diagram that starts with any other
# word is rejected before it is stored, so a stray sentence never becomes a file.
DIAGRAM_TYPES = frozenset({
    "sequenceDiagram", "flowchart", "graph", "classDiagram", "stateDiagram", "stateDiagram-v2",
    "erDiagram", "journey", "gantt", "pie", "mindmap", "timeline", "gitGraph",
    "requirementDiagram", "C4Context", "quadrantChart", "xychart-beta", "sankey-beta",
    "block-beta",
})

_NAME_SEPARATORS = re.compile(r"[^A-Za-z0-9]+")
_FENCE = re.compile(r"\A```[A-Za-z]*[ \t]*\n(.*?)\n?```\s*\Z", re.DOTALL)
_LINKED_FILE = re.compile(r"\[\[file:([A-Za-z0-9][A-Za-z0-9-]*\.mmd)\]")


@dataclass(frozen=True)
class Diagram:
    """One diagram: its file name without the suffix, a title, and the Mermaid source."""

    name: str
    title: str
    mermaid: str

    @property
    def file_name(self) -> str:
        return self.name + DIAGRAM_SUFFIX


def diagram_slug(raw: object) -> str:
    """Return RAW as a file-name stem of letters, digits and hyphens (may be empty)."""
    text = _NAME_SEPARATORS.sub("-", str(raw or "")).strip("-")
    return text[:MAX_NAME_CHARS].strip("-")


def _clean_source(raw: str) -> str:
    """Return the Mermaid source without surrounding whitespace or a code fence."""
    text = raw.strip()
    fenced = _FENCE.match(text)
    if fenced:
        text = fenced.group(1)
    return text.strip()


def _starts_with_known_type(source: str) -> bool:
    for line in source.splitlines():
        stripped = line.strip()
        if not stripped or stripped.startswith("%%"):
            # Blank lines and %% comments and directives may come before the type.
            continue
        return stripped.split()[0] in DIAGRAM_TYPES
    return False


def _title(raw: object, fallback: str) -> str:
    # Square brackets would end an Org link's text early, so they are removed.
    text = " ".join(str(raw or "").replace("[", " ").replace("]", " ").split())
    text = text[:MAX_TITLE_CHARS].strip()
    return text or fallback


def _normalize_one(item: Any) -> Diagram | None:
    if not isinstance(item, dict) or not isinstance(item.get("mermaid"), str):
        return None
    source = _clean_source(item["mermaid"])
    if not source or len(source) > MAX_DIAGRAM_CHARS or not _starts_with_known_type(source):
        return None
    name = diagram_slug(item.get("name")) or diagram_slug(item.get("title")) or DEFAULT_NAME
    return Diagram(name=name, title=_title(item.get("title"), name), mermaid=source + "\n")


def normalize_diagrams(structured: dict[str, Any]) -> list[Diagram]:
    """Return the valid diagrams of a follow-up answer, at most :data:`MAX_DIAGRAMS`.

    A missing or malformed ``diagrams`` field gives no diagrams, so the answer text
    still stands. Invalid diagrams are dropped and logged.
    """
    raw = structured.get("diagrams")
    if not isinstance(raw, list):
        return []
    diagrams: list[Diagram] = []
    dropped = 0
    for item in raw:
        diagram = _normalize_one(item) if len(diagrams) < MAX_DIAGRAMS else None
        if diagram is None:
            dropped += 1
        else:
            diagrams.append(diagram)
    if dropped:
        log.warning("dropped %d invalid or extra diagram(s) from the answer", dropped)
    return diagrams


def link_line(diagram: Diagram) -> str:
    """Return the Org line that links to DIAGRAM's file."""
    return f"Diagram: [[file:{diagram.file_name}][{diagram.title}]]"


def with_links(answer: str, diagrams: list[Diagram]) -> str:
    """Return ANSWER with one link line per stored diagram after it."""
    if not diagrams:
        return answer
    return "\n\n".join([answer, "\n".join(link_line(diagram) for diagram in diagrams)])


def linked_files(text: str) -> set[str]:
    """Return the diagram file names that an Org document links to."""
    return set(_LINKED_FILE.findall(text))
