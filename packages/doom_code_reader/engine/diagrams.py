"""Mermaid diagrams that an answer can refer to.

A follow-up answer may come with diagrams. Each one is validated here, written as
a Mermaid source file beside the explanation document (see :mod:`engine.cache`),
and the answer links to it with an Org file link::

    Diagram: [[file:checkoutUrl-sequence.mmd][Sequence diagram of checkoutUrl]]

The document holds the link and never the diagram text. The Emacs client renders
the file when the reader asks for it. Claude never writes these files: it returns
the Mermaid source in its answer, and the engine stores it.

A diagram can also carry code links. Each link names an element of the diagram (a
participant, a message, or a flowchart node) and the file, line and identifier of the
code behind it. The engine checks each link against the project (see the orchestrator)
and writes the valid ones into the .mmd file as ``%% jump`` comment lines. Mermaid
ignores those lines, and the Emacs client reads them to open the code on a click.
"""

from __future__ import annotations

import json
import logging
import re
from dataclasses import dataclass, replace
from typing import Any

log = logging.getLogger(__name__)

DIAGRAM_SUFFIX = ".mmd"
MAX_DIAGRAMS = 3
MAX_DIAGRAM_CHARS = 20000
MAX_TITLE_CHARS = 120
MAX_NAME_CHARS = 40
DEFAULT_NAME = "diagram"
MAX_LINKS = 30
MAX_LINK_ELEMENT_CHARS = 200
MAX_LINK_FILE_CHARS = 512
MAX_LINK_SYMBOL_CHARS = 80
MAX_LINK_NUMBER = 99
JUMP_PREFIX = "%% jump "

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
_IDENTIFIER = re.compile(r"[A-Za-z0-9_-]+")
_NUMBER_PREFIX = re.compile(r"^\[\d+\]\s*")
_NUMBER_IN_LABEL = re.compile(r"(?<![\w\]])\[(\d+)\] ?")
_PARTICIPANT_LINE = re.compile(r"^\s*(?:participant|actor)\s+(\S+)(?:\s+as\s+(.*?))?\s*$")
_MESSAGE_LINE = re.compile(
    r"^(\s*)([^\s:]+?)\s*(<<-->>|<<->>|--?>>?|--?x|--?\))\s*([+-]?)([^\s:+-][^\s:]*)\s*:\s*(\S.*?)\s*$"
)


@dataclass(frozen=True)
class Link:
    """A diagram element and the code behind it.

    ``element`` is the element's text as the diagram shows it: a participant's name or
    alias, a message's text, or a flowchart node id. ``file`` is relative to the project
    root, ``line`` is 1-based, and ``symbol`` is an identifier that must appear on that line.
    ``number`` is the number that the diagram shows in the element's label, as ``[number]``,
    so the reader can open the code by typing it.
    """

    element: str
    file: str
    line: int
    symbol: str
    number: int
    # True for a link the engine made because the answer gave the arrow none of its own. The
    # arrow then points at the line of the class it goes into, not at the exact call.
    approximate: bool = False


@dataclass(frozen=True)
class Diagram:
    """One diagram: its file name without the suffix, a title, the Mermaid source, and its links."""

    name: str
    title: str
    mermaid: str
    links: tuple[Link, ...] = ()

    @property
    def file_name(self) -> str:
        return self.name + DIAGRAM_SUFFIX

    @property
    def file_text(self) -> str:
        """The text of the .mmd file: the Mermaid source, then one jump comment per link."""
        return with_jump_comments(escape_statement_ends(self.mermaid), self.links)


def diagram_slug(raw: object) -> str:
    """Return RAW as a file-name stem of letters, digits and hyphens (may be empty)."""
    text = _NAME_SEPARATORS.sub("-", str(raw or "")).strip("-")
    return text[:MAX_NAME_CHARS].strip("-")


def _flat(text: str) -> str:
    """Return TEXT with every run of whitespace made a single space."""
    return " ".join(text.split())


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


def _element_in(element: str, source: str) -> bool:
    """Return True when ELEMENT appears in SOURCE. An identifier must be a whole word there."""
    text = _flat(source)
    if _IDENTIFIER.fullmatch(element):
        pattern = r"(?<![A-Za-z0-9_-])" + re.escape(element) + r"(?![A-Za-z0-9_-])"
        return re.search(pattern, text) is not None
    return element in text


def _numbered_on_line(number: int, element: str, source: str) -> bool:
    """Return True when a line of SOURCE shows ``[number]`` together with ELEMENT.

    The number is written in the element's own label, so it sits on the same line.
    """
    token = f"[{number}]"
    return any(token in line and _element_in(element, line) for line in source.splitlines())


def _normalize_link(item: Any, source: str, file_links: bool = False) -> Link | None:
    if not isinstance(item, dict):
        return None
    # The element is stored without its number, as the reader's labels match it.
    element = _NUMBER_PREFIX.sub("", _flat(str(item.get("element") or "")))
    file = item.get("file")
    line = item.get("line")
    symbol = _flat(str(item.get("symbol") or ""))
    number = item.get("number")
    if not element or len(element) > MAX_LINK_ELEMENT_CHARS or not _element_in(element, source):
        return None
    if not isinstance(file, str) or not file.strip() or len(file) > MAX_LINK_FILE_CHARS:
        return None
    if isinstance(line, bool) or not isinstance(line, int) or line < 1:
        return None
    if len(symbol) > MAX_LINK_SYMBOL_CHARS or (not symbol and not file_links):
        return None
    if isinstance(number, bool) or not isinstance(number, int) or not 1 <= number <= MAX_LINK_NUMBER:
        return None
    if not _numbered_on_line(number, element, source):
        return None
    return Link(element=element, file=file.strip(), line=line, symbol=symbol, number=number)


def _normalize_links(raw: Any, source: str, file_links: bool = False) -> tuple[Link, ...]:
    """Return the well-formed links of a diagram, at most :data:`MAX_LINKS`.

    A number names one place in the code: links that share a number must share their file
    and line, and a link to another place with the same number is dropped.
    Whether the file and line hold the symbol is checked later, against the project. With
    ``file_links``, a link names a whole file, so it needs no symbol.
    """
    if not isinstance(raw, list):
        return ()
    links: list[Link] = []
    places: dict[int, tuple[str, int]] = {}
    for item in raw:
        link = _normalize_link(item, source, file_links) if len(links) < MAX_LINKS else None
        if link is None:
            continue
        place = (link.file, link.line)
        if places.setdefault(link.number, place) == place:
            links.append(link)
    if len(links) < len(raw):
        log.info("dropped %d malformed, repeated or extra code link(s)", len(raw) - len(links))
    return tuple(links)


def _normalize_one(item: Any, file_links: bool = False) -> Diagram | None:
    if not isinstance(item, dict) or not isinstance(item.get("mermaid"), str):
        return None
    source = _clean_source(item["mermaid"])
    if not source or len(source) > MAX_DIAGRAM_CHARS or not _starts_with_known_type(source):
        return None
    name = diagram_slug(item.get("name")) or diagram_slug(item.get("title")) or DEFAULT_NAME
    return Diagram(name=name, title=_title(item.get("title"), name), mermaid=source + "\n",
                   links=_normalize_links(item.get("links"), source, file_links))


def normalize_diagrams(structured: dict[str, Any], *, file_links: bool = False) -> list[Diagram]:
    """Return the valid diagrams of a follow-up answer, at most :data:`MAX_DIAGRAMS`.

    A missing or malformed ``diagrams`` field gives no diagrams, so the answer text
    still stands. Invalid diagrams are dropped and logged. With ``file_links``, the links
    name files rather than code, so they need no symbol (see the changed-files question).
    """
    raw = structured.get("diagrams")
    if not isinstance(raw, list):
        return []
    diagrams: list[Diagram] = []
    dropped = 0
    for item in raw:
        diagram = _normalize_one(item, file_links) if len(diagrams) < MAX_DIAGRAMS else None
        if diagram is None:
            dropped += 1
        else:
            diagrams.append(diagram)
    if dropped:
        log.warning("dropped %d invalid or extra diagram(s) from the answer", dropped)
    return diagrams


# Mermaid reads "#name;" as an entity code, whatever the name: #59;, #quot;, #amp;, and
# also a colour such as #fff; in a style line. Its word characters are these.
_ESCAPED_ENTITY = re.compile(r"(#[A-Za-z0-9_]+)#59;")  # #quot#59; from an earlier escape
_ENTITY_OR_SEMICOLON = re.compile(r"(#[A-Za-z0-9_]+;)|;")


def escape_statement_ends(mermaid: str) -> str:
    """Return MERMAID with each semicolon outside a ``%%`` comment written as ``#59;``.

    Mermaid reads a semicolon as the end of a statement, so a label such as
    ``Note over P: one; two`` makes the diagram fail to parse. The entity code ``#59;``
    draws the same character, so the diagram keeps its meaning. A semicolon that ends an
    entity code, such as the one in ``#quot;``, is part of the code, so it stays. A code
    escaped by an earlier version, ``#quot#59;``, is written back as ``#quot;``.
    """
    lines = []
    for line in mermaid.split("\n"):
        if line.lstrip().startswith("%%"):
            lines.append(line)
        else:
            repaired = _ESCAPED_ENTITY.sub(r"\1;", line)
            lines.append(_ENTITY_OR_SEMICOLON.sub(lambda m: m.group(1) or "#59;", repaired))
    return "\n".join(lines)


def with_jump_comments(mermaid: str, links: tuple[Link, ...] | list[Link]) -> str:
    """Return MERMAID with one ``%% jump`` comment line per link, after the diagram.

    Mermaid ignores ``%%`` lines, so the diagram is drawn as it was. The client reads the
    comments to find the code behind each element. Without links the text is unchanged.
    """
    if not links:
        return mermaid
    lines = [
        JUMP_PREFIX + json.dumps(_jump_fields(link), ensure_ascii=False, separators=(",", ":"))
        for link in links
    ]
    return mermaid.rstrip("\n") + "\n" + "\n".join(lines) + "\n"


def _jump_fields(link: Link) -> dict[str, Any]:
    fields: dict[str, Any] = {"element": link.element, "file": link.file, "line": link.line,
                              "number": link.number}
    if link.approximate:
        fields["approximate"] = True
    return fields


def _label(text: str) -> str:
    """Return TEXT as a reader sees it in a label: flattened, and without its number."""
    return _NUMBER_PREFIX.sub("", _flat(text))


def _is_sequence(source: str) -> bool:
    """Return True when SOURCE is a sequence diagram."""
    for line in source.splitlines():
        stripped = line.strip()
        if stripped and not stripped.startswith("%%"):
            return stripped.split()[0] == "sequenceDiagram"
    return False


def complete_links(diagram: Diagram) -> Diagram:
    """Give each arrow into a linked participant a link, and take off numbers that link nothing.

    An arrow into code must point somewhere. When the answer gave the arrow no link of its
    own, the arrow gets the line of the participant it goes into, as an approximate link, and
    its label takes that participant's number. Numbers that no link uses are taken off the
    labels, so the diagram shows only numbers that open something.
    """
    lines = diagram.mermaid.split("\n")
    links = list(diagram.links)
    if links and _is_sequence(diagram.mermaid):
        labels: dict[str, str] = {}
        for line in lines:
            declared = _PARTICIPANT_LINE.match(line)
            if declared:
                labels[declared.group(1)] = _label(declared.group(2) or declared.group(1))
        by_element = {link.element: link for link in links}
        for index, line in enumerate(lines):
            arrow = _MESSAGE_LINE.match(line)
            if arrow is None or len(links) >= MAX_LINKS:
                continue
            text = _label(arrow.group(6))
            target = by_element.get(labels.get(arrow.group(5), arrow.group(5)))
            if target is None or text in by_element:
                continue
            lines[index] = f"{line[:arrow.start(6)]}[{target.number}] {text}{line[arrow.end(6):]}"
            links.append(Link(element=text, file=target.file, line=target.line, symbol=target.symbol,
                              number=target.number, approximate=True))
    used = {link.number for link in links}
    source = _NUMBER_IN_LABEL.sub(lambda found: found.group(0) if int(found.group(1)) in used else "",
                                  "\n".join(lines))
    return replace(diagram, mermaid=source, links=tuple(links))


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
