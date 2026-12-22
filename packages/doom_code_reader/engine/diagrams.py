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
from collections.abc import Callable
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
# The first line of a flowchart file. Mermaid's default layout draws each arrow label where it falls, so two
# labels can lie on top of each other, and the ELK layout keeps them apart. The engine writes this line and
# the model never does, so it is taken off again when a file is read back (see read_jump_links).
RENDERER_LINE = '%%{init: {"flowchart": {"defaultRenderer": "elk"}}}%%'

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
        """The text of the .mmd file: a flowchart's renderer line, the Mermaid source, then a jump comment per link."""
        return with_jump_comments(
            with_renderer(escape_statement_ends(quote_arrow_labels(self.mermaid))), self.links)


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


# A flowchart arrow's label between pipes, as in A -->|text| B.
_PIPE_LABEL = re.compile(r"\|([^|]*)\|")
# The characters that Mermaid reads as the start of a shape, or of an animation, in a label that is not
# quoted. A label with one of them is written in quotes.
_LABEL_NEEDS_QUOTES = re.compile(r'[\[\](){}@"]')


def quote_arrow_labels(mermaid: str) -> str:
    """Return MERMAID with each flowchart arrow label that needs it written in quotes.

    Mermaid takes a bracket inside an unquoted label between pipes as the start of a box, so a label such as
    ``A -->|14. [13] Submit| B`` makes the diagram fail to parse. The label is written as ``|"14. [13] Submit"|``,
    and a straight quote inside it as ``#quot;``. A label already in quotes, a comment, and a sequence diagram
    are returned as they are.
    """
    if not _is_flowchart(mermaid):
        return mermaid
    lines = []
    for line in mermaid.split("\n"):
        if line.lstrip().startswith("%%"):
            lines.append(line)
        else:
            lines.append(_PIPE_LABEL.sub(_quoted_label, line))
    return "\n".join(lines)


def _quoted_label(match: re.Match[str]) -> str:
    """Return the arrow label MATCH, with its pipes, written in quotes when it needs them.

    A label is already in quotes when its outer quotes are the only ones. One with a straight quote inside
    is written again, so that the inner quote is ``#quot;``.
    """
    label = match.group(1)
    text = label
    if len(label) >= 2 and label[0] == '"' and label[-1] == '"':
        text = label[1:-1]
        if '"' not in text:
            return match.group(0)
    if not _LABEL_NEEDS_QUOTES.search(text):
        return match.group(0)
    return '|"' + text.replace('"', "#quot;") + '"|'


def _is_flowchart(source: str) -> bool:
    """Return True when SOURCE is a flowchart or a graph, which Mermaid lays out as a flowchart."""
    for line in source.splitlines():
        stripped = line.strip()
        if stripped and not stripped.startswith("%%"):
            return stripped.split()[0] in ("flowchart", "graph")
    return False


def with_renderer(mermaid: str) -> str:
    """Return MERMAID with :data:`RENDERER_LINE` before it, when it is a flowchart that names no renderer.

    A sequence diagram is returned as it is, as ELK lays out only flowcharts. A flowchart that names its
    own renderer keeps it.
    """
    if not _is_flowchart(mermaid) or "defaultRenderer" in mermaid:
        return mermaid
    return RENDERER_LINE + "\n" + mermaid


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


# The diagram types that can show the flow of a change: a sequence diagram, or a flowchart whose
# arrows carry their step numbers.
FLOW_TYPES = frozenset({"sequenceDiagram", "flowchart", "graph"})
_ARROW = re.compile(r"-->|==>|===|---|-\.->|-\.-")
# A step number at the start of an arrow's label: |"1. text"| or -- "1. text" -->.
_STEP_LABEL = re.compile(r'(?:\|\s*"?|--\s*"?)\d+\.\s')


def with_autonumber(diagram: Diagram) -> Diagram:
    """Return DIAGRAM with ``autonumber`` added after the header of a sequence diagram.

    Mermaid then numbers the messages in the order they are written, so the reader sees which step
    runs first and which runs last. Other diagrams, and sequence diagrams that already number
    their messages, are returned as they are.
    """
    if not _is_sequence(diagram.mermaid):
        return diagram
    lines = diagram.mermaid.split("\n")
    if any(line.strip() == "autonumber" for line in lines):
        return diagram
    header = next(index for index, line in enumerate(lines)
                  if line.strip() and not line.strip().startswith("%%"))
    lines.insert(header + 1, "    autonumber")
    return replace(diagram, mermaid="\n".join(lines))


def flow_problem(diagram: Diagram, changed: frozenset[str]) -> str | None:
    """Return why DIAGRAM does not show the flow of the change, or None when it does.

    The flow is a sequence diagram or a flowchart. It numbers and links at least one of the
    CHANGED files, and it has steps: a sequence diagram has messages, and every arrow of a flowchart
    has its step number in its label. Whether its callers and services are right is for the model.
    """
    lines = [line.strip() for line in diagram.mermaid.split("\n")
             if line.strip() and not line.strip().startswith("%%")]
    if not lines or lines[0].split()[0] not in FLOW_TYPES:
        return "it is not a sequence diagram or a flowchart"
    if not any(link.file in changed for link in diagram.links):
        return "no changed file is numbered and linked in it"
    if _is_sequence(diagram.mermaid):
        if not any(_MESSAGE_LINE.match(line) for line in lines):
            return "it has no messages between its participants"
        return None
    arrows = [line for line in lines if _ARROW.search(line)]
    if not arrows:
        return "it has no arrows between its boxes"
    if not all(_STEP_LABEL.search(line) for line in arrows):
        return 'an arrow has no step number in its label, such as A -->|"1. Starts the run"| B'
    return None


# The files that draw a screen. A box, or a participant, that names one of them, or is linked to one, is
# part of the user interface, and an arrow into or out of it says what the reader sees there.
UI_SUFFIXES = (".tsx", ".jsx", ".html", ".htm", ".vue", ".svelte")
_UI_FILE = re.compile(r"[\w@./-]+\.(?:tsx|jsx|html?|vue|svelte)\b")
# The control or screen the reader sees, named in quotes: a button, a dialog or a page.
_UI_TEXT = re.compile(r'\b(?:button|dialog|page)\s+[\u201c"]([^\u201d"\n]+)[\u201d"]')
# An arrow that involves no control: the page loads, or no button is pressed.
_UI_NO_CONTROL = re.compile(r"\bpage load\b|\bno button\b", re.IGNORECASE)
# A flowchart arrow's label: |...| after the arrow, or -- ... --> between the boxes.
_EDGE_LABEL = re.compile(r"\s*\|(.*?)\|")
_DASHED_LABEL = re.compile(r"[A-Za-z_][\w-]*\s*--\s*(.*?)\s*--?>")
_QUOTED_EDGE_LABEL = re.compile(r'\|"(.*?)"\|')


def escape_arrow_quotes(mermaid: str) -> str:
    """Return MERMAID with each straight quote inside a quoted flowchart label written as ``#quot;``.

    A label is quoted, as in ``|"5. Start (button "Save")"|``, and a quote inside it would end the
    label early. The entity ``#quot;`` draws the same character. Comments and sequence diagrams are
    returned as they are.
    """
    lines = []
    for line in mermaid.split("\n"):
        if line.lstrip().startswith("%%") or '|"' not in line:
            lines.append(line)
            continue
        lines.append(_QUOTED_EDGE_LABEL.sub(lambda m: '|"' + m.group(1).replace('"', "#quot;") + '"|', line))
    return "\n".join(lines)


def ready_for_flow(diagram: Diagram) -> Diagram:
    """Return DIAGRAM in the form a flow is kept in: its arrow labels escaped, and a sequence autonumbered."""
    return with_autonumber(replace(diagram, mermaid=escape_arrow_quotes(diagram.mermaid)))


def _flow_arrows(source: str) -> list[tuple[str, str, str]]:
    """Return (from, to, label) for each arrow of a flowchart. The label is empty when the arrow has none."""
    arrows = []
    for line in source.split("\n"):
        stripped = line.strip()
        head = re.match(r"[A-Za-z_][\w-]*", stripped)
        arrow = _ARROW.search(stripped)
        if not head or not arrow or stripped.startswith("%%"):
            continue
        rest = stripped[arrow.end():]
        label = ""
        edge = _EDGE_LABEL.match(rest)
        if edge:
            label, rest = _unquoted(edge.group(1)), rest[edge.end():]
        else:
            dashed = _DASHED_LABEL.match(stripped)
            label = _unquoted(dashed.group(1)) if dashed else ""
        target = re.match(r"\s*([A-Za-z_][\w-]*)", rest)
        if target:
            arrows.append((head.group(0), target.group(1), label))
    return arrows


def _message_arrows(source: str) -> list[tuple[str, str, str]]:
    """Return (from, to, text) for each message of a sequence diagram."""
    arrows = []
    for line in source.split("\n"):
        message = _MESSAGE_LINE.match(line)
        if message and not line.strip().startswith("%%"):
            arrows.append((message.group(2), message.group(5), message.group(6)))
    return arrows


def ui_label_problem(diagram: Diagram, found: Callable[[str], bool | None]) -> str | None:
    """Return what the arrows of DIAGRAM lack to show the screen, or None when they have it all.

    An arrow into or out of a part of the user interface must say what the reader sees: a button,
    dialog or page in quotes, or "page load" or "no button" when no control is involved. A part is a
    box or participant that names a screen file, or is linked to one. FOUND says whether a quoted text
    is in the project: False when it is not, and None when the project cannot be searched.
    """
    labels = {element: label for element, (label, _number) in _nodes(diagram.mermaid).items()}
    screens = {link.element for link in diagram.links if link.file.lower().endswith(UI_SUFFIXES)}
    screens |= {element for element, label in labels.items() if _UI_FILE.search(label)}
    arrows = _message_arrows(diagram.mermaid) if _is_sequence(diagram.mermaid) else _flow_arrows(diagram.mermaid)
    problems: list[str] = []
    for start, end, text in arrows:
        if start not in screens and end not in screens:
            continue
        if _UI_NO_CONTROL.search(text):
            continue
        plain = text.replace("#quot;", '"').strip()
        shown = plain if len(plain) <= 60 else plain[:57] + "..."
        quoted = _UI_TEXT.findall(plain)
        if not quoted:
            problems.append(f'the arrow "{shown}" names no button, dialog or page in quotes')
        problems.extend(f'the text "{item}" does not appear in the project'
                        for item in quoted if found(item) is False)
    return "; ".join(dict.fromkeys(problems)) or None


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


# A flowchart box, such as A["[1] label"] or A[label]. A box that is nested in brackets is not one.
_BOX = re.compile(r'(?<![\w-])(\w[\w-]*)\[("[^"]*"|[^\[\]"\n]*)\](?!\])')
_LEADING_NUMBER = re.compile(r"^\[(\d+)\]\s*")
# A label that names a file of the project, such as PayRunDetails/index.tsx.
_FILE_LABEL = re.compile(r"[\w@.-]+(?:/[\w@.-]+)*\.[A-Za-z]{1,6}")


def _unquoted(text: str) -> str:
    text = text.strip()
    return text[1:-1] if len(text) >= 2 and text[0] == text[-1] == '"' else text


def _split_number(text: str) -> tuple[str, int | None]:
    """Return a label without its number, and the number it had (None when it had none)."""
    found = _LEADING_NUMBER.match(text.strip())
    return _label(text), int(found.group(1)) if found else None


def _valid_number(number: object) -> bool:
    return isinstance(number, int) and not isinstance(number, bool) and 1 <= number <= MAX_LINK_NUMBER


def _nodes(source: str) -> dict[str, tuple[str, int | None]]:
    """Return each box of a flowchart and each participant of a sequence diagram.

    The value is the box's label without its number, and the number on it (None when it has none).
    """
    nodes: dict[str, tuple[str, int | None]] = {}
    for line in source.split("\n"):
        if line.strip().startswith("%%"):
            continue
        declared = _PARTICIPANT_LINE.match(line)
        if declared:
            nodes.setdefault(declared.group(1), _split_number(declared.group(2) or declared.group(1)))
            continue
        for box in _BOX.finditer(line):
            nodes.setdefault(box.group(1), _split_number(_unquoted(box.group(2))))
    return nodes


def set_number(source: str, element: str, number: int | None) -> str:
    """Return SOURCE with the label of ELEMENT numbered NUMBER, or with its number taken off when None.

    A flowchart box gets a quoted label with the number first. A sequence participant gets its number
    through an alias, so the number is on the same line as the participant.
    """
    name = re.escape(element)
    prefix = f"[{number}] " if number is not None else ""

    def box(match: re.Match[str]) -> str:
        return f'{element}["{prefix}{_label(_unquoted(match.group(1)))}"]'

    def participant(match: re.Match[str]) -> str:
        head, alias = match.group(1), match.group(2)
        if alias is None and number is None:
            return match.group(0)
        label = _label(alias) if alias is not None else element
        return f"{head}{element} as {prefix}{label}"

    source = re.sub(rf'(?<![\w-]){name}\[("[^"]*"|[^\[\]"\n]*)\](?!\])', box, source)
    return re.sub(rf"^([ \t]*(?:participant|actor)[ \t]+){name}(?:[ \t]+as[ \t]+(.*?))?[ \t]*$", participant,
                  source, flags=re.MULTILINE)


def number_unlabelled_links(structured: dict[str, Any]) -> dict[str, Any]:
    """Return STRUCTURED with the number of each linked box written on its label, where the answer left it off.

    A link names its box by the number on the box's label. A link whose box has no number on its label is
    dropped, although the link itself is right. Here the link's number goes on the label, when no other box
    has that number. Labels that already have a number are left as they are.
    """
    raw = structured.get("diagrams")
    if not isinstance(raw, list):
        return structured
    items: list[Any] = []
    for item in raw:
        if isinstance(item, dict) and isinstance(item.get("mermaid"), str) and isinstance(item.get("links"), list):
            source = _clean_source(item["mermaid"])
            nodes = _nodes(source)
            used = {number for _label_text, number in nodes.values() if number is not None}
            for link in item["links"]:
                if not isinstance(link, dict):
                    continue
                element = _NUMBER_PREFIX.sub("", _flat(str(link.get("element") or "")))
                number = link.get("number")
                if element in nodes and nodes[element][1] is None and _valid_number(number) and number not in used:
                    source = set_number(source, element, number)
                    used.add(number)
            item = {**item, "mermaid": source}
        items.append(item)
    return {**structured, "diagrams": items}


def read_jump_links(text: str) -> tuple[str, tuple[Link, ...]]:
    """Split a diagram file into its Mermaid source and the code links its ``%% jump`` lines hold.

    A jump line that does not read as a link is skipped, as the diagram is still drawn without it.
    The renderer line that the engine writes is left out too, as the model never wrote it.
    """
    source_lines: list[str] = []
    links: list[Link] = []
    for line in text.split("\n"):
        if line == RENDERER_LINE:
            continue
        if not line.startswith(JUMP_PREFIX):
            source_lines.append(line)
            continue
        try:
            item = json.loads(line[len(JUMP_PREFIX):])
        except ValueError:
            continue
        if not isinstance(item, dict):
            continue
        element, file, line_no, number = item.get("element"), item.get("file"), item.get("line"), item.get("number")
        symbol = item.get("symbol") or ""
        if (isinstance(element, str) and isinstance(file, str) and isinstance(symbol, str)
                and isinstance(line_no, int) and not isinstance(line_no, bool) and _valid_number(number)):
            links.append(Link(element=element, file=file, line=line_no, symbol=symbol, number=number,
                              approximate=bool(item.get("approximate"))))
    return "\n".join(source_lines).rstrip("\n"), tuple(links)


def carry_links(diagram: Diagram, previous: tuple[str, tuple[Link, ...]]) -> Diagram:
    """Give each box its link from the previous version of the diagram, when the box keeps its label.

    A change often rewrites a diagram but leaves most boxes as they were, and their code has not changed.
    Such a box keeps its link, with the number it had, and no model call is needed. A box keeps its
    number unless another place has that number now, and then it gets the next free number. A box that
    has no link after this has no number, so no number points at a place it does not show.
    """
    old_source, old_links = previous
    old_nodes = _nodes(old_source)
    old_by_element = {link.element: link for link in old_links}
    nodes = _nodes(diagram.mermaid)
    links = list(diagram.links)
    places: dict[int, tuple[str, int]] = {}
    for link in links:
        places.setdefault(link.number, (link.file, link.line))
    linked = {link.element for link in links}
    source = diagram.mermaid
    for element, (label, _number) in nodes.items():
        old = old_by_element.get(element)
        if element in linked or old is None or element not in old_nodes or old_nodes[element][0] != label:
            continue
        place = (old.file, old.line)
        number = old.number
        if places.get(number, place) != place:
            number = max(places, default=0) + 1
            if number > MAX_LINK_NUMBER:
                continue
        places[number] = place
        links.append(Link(element=element, file=old.file, line=old.line, symbol=old.symbol, number=number))
        linked.add(element)
        source = set_number(source, element, number)
    for element, (_label_text, number) in nodes.items():
        if element not in linked and number is not None:
            source = set_number(source, element, None)
    return replace(diagram, mermaid=source, links=tuple(links))


def unlinked_file_labels(diagram: Diagram) -> list[str]:
    """Return the labels of the boxes that name a file and have no link."""
    linked = {link.element for link in diagram.links}
    return [label for element, (label, _number) in _nodes(diagram.mermaid).items()
            if element not in linked and _FILE_LABEL.fullmatch(label)]


def dropped_link_elements(structured: dict[str, Any], diagram: Diagram) -> list[str]:
    """Return the elements of the links the answer gave for DIAGRAM that DIAGRAM does not keep.

    The answer's first valid diagram is the one compared, as :func:`normalize_diagrams` takes it.
    """
    raw = structured.get("diagrams")
    if not isinstance(raw, list):
        return []
    kept = {link.element for link in diagram.links}
    for item in raw:
        if not isinstance(item, dict) or _normalize_one(item) is None:
            continue
        given = item.get("links")
        dropped: list[str] = []
        for link in given if isinstance(given, list) else []:
            if isinstance(link, dict):
                element = _NUMBER_PREFIX.sub("", _flat(str(link.get("element") or "")))
                if element and element not in kept and element not in dropped:
                    dropped.append(element)
        return dropped
    return []


def file_link_line(file_name: str, title: str) -> str:
    """Return the Org line that links to the diagram file FILE_NAME, under TITLE."""
    return f"Diagram: [[file:{file_name}][{title}]]"


def link_line(diagram: Diagram) -> str:
    """Return the Org line that links to DIAGRAM's file."""
    return file_link_line(diagram.file_name, diagram.title)


def with_links(answer: str, diagrams: list[Diagram]) -> str:
    """Return ANSWER with one link line per stored diagram after it."""
    if not diagrams:
        return answer
    return "\n\n".join([answer, "\n".join(link_line(diagram) for diagram in diagrams)])


def linked_files(text: str) -> set[str]:
    """Return the diagram file names that an Org document links to."""
    return set(_LINKED_FILE.findall(text))
