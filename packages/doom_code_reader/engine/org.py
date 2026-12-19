"""Explanations as Org-mode documents.

An explanation is one Org document. The same text is the cache entry on disk and
the text the reader's right pane shows, so each section can be folded and unfolded
with TAB. The layout is::

    #+TITLE: lisp/foo.el
    #+STARTUP: overview
    #+OPTIONS: ^:nil

    * Summary
      :PROPERTIES:
      :KIND: summary
      :END:
      What the file is for.

    * Lines 19–21 · Read the name
      :PROPERTIES:
      :KIND: section
      :SECTION_ID: 9f2c1a0e-s2
      :LINES: 19-21
      :END:
      What these lines do.

    ** Detail explanation
       :PROPERTIES:
       :KIND: detail
       :END:
       - 19 · last_name = name.split()[-1]
         The last word of the name, which is the family name here.

    ** Question: what is last_name?
       :PROPERTIES:
       :KIND: question
       :CREATED: 2026-11-22T10:00:00.000000+00:00
       :END:
       The answer.

    * Dependencies
      :PROPERTIES:
      :KIND: dependencies
      :END:
      - json

Body text is indented by two spaces, so text from the model can never start a
heading, a property drawer or a keyword. :func:`render` is the only writer of this
format and :func:`parse` the only reader, so the two stay in step.
"""

from __future__ import annotations

import json
import re
from dataclasses import dataclass, field
from typing import Any

INDENT = "  "

SUMMARY_KIND = "summary"
SECTION_KIND = "section"
QUESTION_KIND = "question"
# The line-by-line explanation of a section: a subsection, shown before its questions.
DETAIL_KIND = "detail"
DETAIL_TITLE = "Detail explanation"
# Group headings, in the order they are shown. Each holds a list of strings, except "warnings",
# which holds code and message pairs, and "changed_files", which is absent (None) until it is
# worked out, and is then a list that may be empty (see engine/changed_files.py).
CHANGED_FILES_KIND = "changed_files"
CHANGED_FILES_TITLE = "Changed files"
# An answer to a question about the whole change, under the list: one entry per diagram, or one for
# an answer without a diagram. Its heading is a level 3, under the Diagrams heading.
CHANGED_ANSWER_KIND = "changed_answer"
CHANGED_DIAGRAMS_HEADING = "** Diagrams"
# A diagram that a section question shows has its own node, a level 3 heading under the question.
# Its questions are level 4 headings under the node. A changed answer's diagram is already its node,
# so its questions are nested under it the same way. Both use the kind below.
DIAGRAM_KIND = "diagram"
DIAGRAM_QUESTION_KIND = "diagram_question"
LIST_GROUPS = (("dependencies", "Dependencies"), ("data_flow", "Data flow"),
               (CHANGED_FILES_KIND, CHANGED_FILES_TITLE), ("notes", "Notes"))
WARNINGS_KIND = "warnings"
WARNINGS_TITLE = "Warnings"

_SECTION_HEADING = re.compile(r"^\* Lines \d+–\d+(?: · (.*))?$")
_QUESTION_HEADING = re.compile(r"^\*\* Question: (.*)$")
# A question about one line is written under that line's item. Its first line names the line, and
# its answer is indented further. It is not a heading: a heading would fold away the items after it.
_LINE_QUESTION_LINE = re.compile(r"^\s{2,}Question about line (\d+) \(asked (\S+), ([0-9a-f]*)\): (.*)$")
# A detail item is "  - LINE", and its explanation is the indented line under it. Items written
# before the code was left out, "  - LINE · code", are still read, and the code is dropped.
_DETAIL_ITEM = re.compile(r"^  - (\d+)(?: ·.*)?$")
_DETAIL_TEXT = re.compile(r"^    (.*)$")
_LINES_VALUE = re.compile(r"^(\d+)-(\d+)$")
_PROPERTY = re.compile(r"^:([A-Za-z_][A-Za-z0-9_\-]*):(?: (.*))?$")
_WARNING_ITEM = re.compile(r"^\[([^\]]*)\] ?(.*)$")
# The node of a diagram under a section question, and the link line that a diagram's answer has.
_DIAGRAM_NODE_HEADING = re.compile(r"^\*\*\* Diagram: \[\[file:([^\]]+)\]\[(.*)\]\]$")
_DIAGRAM_LINK_LINE = re.compile(r"^Diagram: \[\[file:([^\]]+)\]\[(.*)\]\]$")
_DIAGRAM_QUESTION_HEADING = re.compile(r"^\*\*\*\* Question: (.*)$")
_TITLE_KEYWORD = re.compile(r"^#\+TITLE: ?(.*)$")
_PROJECT_KEYWORD = re.compile(r"^#\+PROJECT: ?(.*)$")
_KEY_KEYWORD = re.compile(r"^#\+KEY: ?(.*)$")
_MODEL_KEYWORD = re.compile(r"^#\+MODEL: ?(.*)$")
_BLOB_KEYWORD = re.compile(r"^#\+BLOB: ?(.*)$")
_CARRIED_KEYWORD = re.compile(r"^#\+CARRIED_FROM: ?(.*)$")
# The inputs of the cache key, as JSON, so that the key can be rebuilt for another project (see engine/archive.py).
_KEY_PARTS_KEYWORD = re.compile(r"^#\+KEY_PARTS: ?(.*)$")


class DocumentError(Exception):
    """The text is not an explanation document this module wrote."""


@dataclass
class Question:
    """One question asked about a section, or about one line of it, and its answer.

    A question about one line has ``line`` set. It is written under that line's detail
    entry. ``fingerprint`` is the line's fingerprint when it was asked (see
    engine.models.response.detail_fingerprint), so a refresh keeps it only while the line
    is the same.
    """

    question: str
    answer: str
    created_at: str
    line: int | None = None
    fingerprint: str = ""
    # Questions about a diagram that this question shows, keyed by the diagram's file name. Each one
    # is written under the diagram's node, so it is kept with the question that shows the diagram.
    diagram_followups: dict[str, list[Question]] = field(default_factory=dict)


@dataclass
class ChangedAnswer:
    """An answer to a question about the files the branch changed.

    ``title`` is the heading: the diagram's title, or the question for an answer without one.
    ``file`` is the diagram's file name ("" for an answer without a diagram). ``answer`` is the
    answer's text, with the diagram's link line under it when there is one. ``followups`` are the
    questions asked about the diagram, which are written under the answer's heading.
    """

    title: str
    question: str
    answer: str
    file: str = ""
    created_at: str = ""
    followups: list[Question] = field(default_factory=list)


@dataclass
class DetailLine:
    """What one line of code does. The code itself is not stored: the source pane shows it."""

    line: int
    explanation: str


@dataclass
class Section:
    """One explained range of source lines, with the questions asked about it."""

    id: str
    source_start: int
    source_end: int
    title: str
    explanation: str
    followups: list[Question] = field(default_factory=list)
    refreshed_at: str | None = None
    # Line-by-line explanation, one entry per line of code, in file order. Empty until requested.
    detail: list[DetailLine] = field(default_factory=list)
    # Fingerprint of the lines the detail was made from (see engine/models/response.py). A refresh
    # keeps the detail only while the file still has those lines. Empty when there is no detail.
    detail_fingerprint: str = ""
    # Questions about single lines. Each has ``line`` set, and is written under that line's entry.
    line_followups: list[Question] = field(default_factory=list)


@dataclass
class Document:
    """A whole explanation: summary, sections in file order, and the lists."""

    file: str = ""
    # The project root, the cache key of this explanation (see engine/cache.py), and the
    # model it was made with ("default" for the CLI's own). The client checks the model
    # before it shows a saved explanation without asking the engine.
    project: str = ""
    key: str = ""
    model: str = ""
    # The git blob id of the file content this explanation describes (see engine/versions.py). Empty
    # for an explanation saved before versions existed. ``carried_from`` is the blob of the earlier
    # version whose unchanged sections were carried over, or empty when it was explained in full.
    blob: str = ""
    carried_from: str = ""
    # The inputs that the key was computed from (engine/orchestrator.py, _key_parts). None for an
    # explanation saved before they were recorded, whose key can then not be rebuilt for another project.
    key_parts: dict[str, Any] | None = None
    summary: str = ""
    sections: list[Section] = field(default_factory=list)
    dependencies: list[str] = field(default_factory=list)
    data_flow: list[str] = field(default_factory=list)
    notes: list[str] = field(default_factory=list)
    # The files the branch changed, compared with its main branch, and that branch's name. None
    # when the list is not in the explanation. It comes from git, not from Claude.
    changed_files: list[str] | None = None
    changed_base: str = ""
    # The answers to questions about the whole change, in the order they were asked.
    changed_answers: list[ChangedAnswer] = field(default_factory=list)
    # Each warning is a dict with "code", "message" and "section_id" (always None here).
    warnings: list[dict[str, Any]] = field(default_factory=list)

    def find_section(self, start: int, end: int) -> Section | None:
        """Return the section that covers exactly the lines START..END, or None."""
        for section in self.sections:
            if section.source_start == start and section.source_end == end:
                return section
        return None


# -- writing -----------------------------------------------------------------


def _one_line(text: object) -> str:
    """Collapse text to one line, for headings, property values and list items."""
    return " ".join(str(text).split())


def code_text(raw: str) -> str:
    """Return one line of source as it is stored: tabs become four spaces, and the line
    ending and trailing spaces go. Leading spaces stay, because the indentation is part
    of what the reader reads."""
    return str(raw).replace("\r", "").expandtabs(4).rstrip()


def _body(text: str, indent: str = INDENT) -> list[str]:
    """Indent free text so that no line of it can start a heading or a drawer."""
    lines = []
    for raw in str(text).replace("\r\n", "\n").replace("\r", "\n").split("\n"):
        line = raw.rstrip()
        lines.append(indent + line if line else "")
    return lines


def _drawer(props: list[tuple[str, str]]) -> list[str]:
    return [INDENT + ":PROPERTIES:",
            *[f"{INDENT}:{key}: {_one_line(value)}" for key, value in props],
            INDENT + ":END:"]


def _render_line_question(entry: Question, indent: str) -> list[str]:
    """A question about one line: its first line names the line, and the answer is indented under
    it. ``indent`` is how far the question is indented: under the line's item, or at the top level
    of the detail explanation when the line has no item any more."""
    head = (f"{indent}Question about line {entry.line} (asked {entry.created_at}, "
            f"{entry.fingerprint}): {_one_line(entry.question)}")
    # The answer is in a drawer, so that TAB can fold it away. Org's TAB folds a drawer from its
    # first line, and a folded drawer hides only its own lines.
    return [head, f"{indent}:ANSWER:", *_body(entry.answer, INDENT * 3), f"{indent}:END:"]


def _render_detail(section: Section) -> list[str]:
    """One item per line of code: its number, then its explanation underneath. A question about a
    line follows that line's item. A question whose line has no item is written after the last
    item, so that it is kept. The code is not repeated, because the source pane shows it."""
    by_line: dict[int | None, list[Question]] = {}
    for entry in section.line_followups:
        by_line.setdefault(entry.line, []).append(entry)
    out: list[str] = []
    for item in section.detail:
        out.append(f"{INDENT}- {item.line}")
        out.append(f"{INDENT * 2}{_one_line(item.explanation)}".rstrip())
        for entry in by_line.pop(item.line, []):
            out += _render_line_question(entry, INDENT * 2)
    for line in sorted(by_line, key=lambda number: number or 0):
        for entry in by_line[line]:
            out += _render_line_question(entry, INDENT)
    return out


def _render_section(section: Section) -> list[str]:
    heading = f"* Lines {section.source_start}–{section.source_end}"
    if section.title.strip():
        heading += f" · {_one_line(section.title)}"
    props = [("KIND", SECTION_KIND), ("SECTION_ID", section.id),
             ("LINES", f"{section.source_start}-{section.source_end}")]
    if section.refreshed_at:
        props.append(("REFRESHED", section.refreshed_at))
    lines = [heading, *_drawer(props), *_body(section.explanation), ""]
    if section.detail or section.line_followups:
        detail_props = [("KIND", DETAIL_KIND)]
        if section.detail_fingerprint:
            detail_props.append(("FINGERPRINT", section.detail_fingerprint))
        lines += [f"** {DETAIL_TITLE}", *_drawer(detail_props), *_render_detail(section), ""]
    for entry in section.followups:
        lines += _render_question(entry)
    return lines


def _split_links(answer: str) -> tuple[str, list[tuple[str, str]]]:
    """Return ANSWER without its diagram link lines, and the (file, title) of each link, in order."""
    body: list[str] = []
    links: list[tuple[str, str]] = []
    for line in str(answer).replace("\r\n", "\n").split("\n"):
        match = _DIAGRAM_LINK_LINE.match(line.strip())
        if match:
            links.append((match.group(1), match.group(2)))
        else:
            body.append(line)
    return "\n".join(body).strip(), links


def _render_diagram_question(entry: Question) -> list[str]:
    """A question about a diagram, as a level 4 heading under the diagram's node."""
    return [f"**** Question: {_one_line(entry.question)}",
            *_drawer([("KIND", DIAGRAM_QUESTION_KIND), ("CREATED", entry.created_at)]),
            *_body(entry.answer), ""]


def _render_question(entry: Question) -> list[str]:
    """A question about a section: its answer, then a node for each diagram the answer shows.

    The diagram's link is written in its node, not in the answer. The questions asked about the
    diagram are nested under the node. A diagram that has questions but no link in the answer is
    still written, so that its questions are kept.
    """
    body, links = _split_links(entry.answer)
    lines = [f"** Question: {_one_line(entry.question)}",
             *_drawer([("KIND", QUESTION_KIND), ("CREATED", entry.created_at)]),
             *_body(body), ""]
    linked = {file for file, _title in links}
    orphans = [(file, file.rsplit(".", 1)[0]) for file in entry.diagram_followups if file not in linked]
    for file, title in [*links, *orphans]:
        lines += [f"*** Diagram: [[file:{file}][{_one_line(title)}]]",
                  *_drawer([("KIND", DIAGRAM_KIND), ("DIAGRAM", file)])]
        for followup in entry.diagram_followups.get(file, []):
            lines += _render_diagram_question(followup)
    return lines


def _render_changed_answer(answer: ChangedAnswer) -> list[str]:
    props = [("KIND", CHANGED_ANSWER_KIND), ("QUESTION", answer.question)]
    if answer.file:
        props.append(("DIAGRAM", answer.file))
    props.append(("CREATED", answer.created_at))
    lines = [f"*** {_one_line(answer.title)}", *_drawer(props), *_body(answer.answer), ""]
    for followup in answer.followups:
        lines += _render_diagram_question(followup)
    return lines


def _render_changed_files(doc: Document) -> list[str]:
    """The changed files group. It is written when the list is there, even when it is empty, so
    that a branch with no changes still shows what it was compared with. The answers to questions
    about the change follow the list, under a Diagrams heading."""
    if doc.changed_files is None:
        return []
    base = _one_line(doc.changed_base)
    heading = f"* {CHANGED_FILES_TITLE}" + (f" · compared with {base}" if base else "")
    props = [("KIND", CHANGED_FILES_KIND)] + ([("BASE", base)] if base else [])
    # Each file shows its name, and its full path is the item nested under the name. A path keeps
    # its spaces exactly, because the reader opens the file by that name. Only line breaks, which
    # a path cannot show in one line, are replaced.
    lines = [heading, *_drawer(props)]
    for path in doc.changed_files:
        path = str(path).replace("\r", " ").replace("\n", " ")
        lines.append(f"{INDENT}- {path.rsplit('/', 1)[-1]}")
        lines.append(f"{INDENT * 2}- {path}")
    lines.append("")
    if doc.changed_answers:
        lines.append(CHANGED_DIAGRAMS_HEADING)
        for answer in doc.changed_answers:
            lines += _render_changed_answer(answer)
    return lines


def render(doc: Document) -> str:
    """Return the Org text of ``doc``. Empty groups are left out."""
    out: list[str] = [f"#+TITLE: {_one_line(doc.file) or 'Explanation'}"]
    if doc.project:
        out.append(f"#+PROJECT: {_one_line(doc.project)}")
    if doc.key:
        out.append(f"#+KEY: {_one_line(doc.key)}")
    if doc.key_parts:
        out.append(f"#+KEY_PARTS: {_one_line(json.dumps(doc.key_parts, sort_keys=True, ensure_ascii=False, separators=(',', ':')))}")
    if doc.model:
        out.append(f"#+MODEL: {_one_line(doc.model)}")
    if doc.blob:
        out.append(f"#+BLOB: {_one_line(doc.blob)}")
    if doc.carried_from:
        out.append(f"#+CARRIED_FROM: {_one_line(doc.carried_from)}")
    out += ["#+STARTUP: overview", "#+OPTIONS: ^:nil", ""]
    if doc.summary.strip():
        out += ["* Summary", *_drawer([("KIND", SUMMARY_KIND)]), *_body(doc.summary), ""]
    for section in doc.sections:
        out += _render_section(section)
    for attr, title in LIST_GROUPS:
        if attr == CHANGED_FILES_KIND:
            out += _render_changed_files(doc)
            continue
        items = getattr(doc, attr)
        if items:
            out += [f"* {title}", *_drawer([("KIND", attr)]),
                    *[f"{INDENT}- {_one_line(item)}" for item in items], ""]
    if doc.warnings:
        items = [f"[{_one_line(w.get('code') or 'warning')}] {_one_line(w.get('message') or '')}"
                 for w in doc.warnings]
        out += [f"* {WARNINGS_TITLE}", *_drawer([("KIND", WARNINGS_KIND)]),
                *[f"{INDENT}- {item}" for item in items], ""]
    return "\n".join(out).rstrip("\n") + "\n"


def document_from_payload(payload: dict[str, Any], *, file: str, project: str = "", key: str = "",
                          model: str = "") -> Document:
    """Build a :class:`Document` from a validated explanation payload (see ``normalize_output``)."""
    sections = [
        Section(
            id=entry["id"],
            source_start=entry["source_start"],
            source_end=entry["source_end"],
            title=entry["title"],
            explanation=entry["explanation"],
        )
        for entry in payload.get("sections", [])
    ]
    warnings = [
        {"code": str(entry.get("code") or "warning"), "message": str(entry.get("message") or ""),
         "section_id": None}
        for entry in payload.get("warnings", [])
    ]
    return Document(
        file=file,
        project=project,
        key=key,
        model=model,
        summary=str(payload.get("summary") or ""),
        sections=sections,
        dependencies=list(payload.get("dependencies", [])),
        data_flow=list(payload.get("data_flow", [])),
        notes=list(payload.get("notes", [])),
        warnings=warnings,
    )


# -- reading -----------------------------------------------------------------


@dataclass
class _Block:
    level: int
    heading: str
    lines: list[str]


def _split_drawer(lines: list[str]) -> tuple[dict[str, str], list[str]]:
    """Split a block's lines into its property drawer (if any) and its body."""
    index = 0
    while index < len(lines) and not lines[index].strip():
        index += 1
    if index >= len(lines) or lines[index].strip() != ":PROPERTIES:":
        return {}, lines
    props: dict[str, str] = {}
    end = index + 1
    while end < len(lines) and lines[end].strip() != ":END:":
        match = _PROPERTY.match(lines[end].strip())
        if match and match.group(2) is not None:
            props[match.group(1)] = match.group(2).strip()
        end += 1
    if end >= len(lines):
        raise DocumentError("a property drawer is not closed")
    return props, lines[end + 1:]


def _unindent(lines: list[str], indent: str = INDENT) -> str:
    text = [line[len(indent):] if line.startswith(indent) else line for line in lines]
    return "\n".join(text).strip()


def _items(lines: list[str]) -> list[str]:
    items = []
    for line in lines:
        stripped = line.strip()
        if stripped.startswith("- ") and stripped[2:].strip():
            items.append(stripped[2:].strip())
    return items


def _changed_paths(lines: list[str]) -> list[str]:
    """The full paths of a Changed files group. Each file is `  - NAME`, and its full path is the
    item nested under it, `    - PATH`. An item with nothing nested under it is the path itself,
    as an explanation written before the names were shown."""
    paths: list[str] = []
    name: str | None = None
    for line in lines:
        stripped = line.strip()
        if not stripped.startswith("- ") or not stripped[2:].strip():
            continue
        text = stripped[2:].strip()
        if line.startswith(INDENT * 2) and name is not None:
            paths.append(text)
            name = None
        else:
            if name is not None:
                paths.append(name)
            name = text
    if name is not None:
        paths.append(name)
    return paths


def _parse_detail(body: list[str]) -> tuple[list[DetailLine], list[Question]]:
    """Read the items and the questions about lines written by :func:`_render_detail`.

    A question about a line is its first line, then its answer, which is indented further than
    the question. The answer ends at the first line that is not indented that far; blank lines
    inside it are kept. Lines that match none of the forms are ignored.
    """
    entries: list[DetailLine] = []
    questions: list[Question] = []
    open_question: tuple[re.Match[str], list[str]] | None = None
    in_drawer = False  # inside the :ANSWER: drawer of the open question

    def close() -> None:
        nonlocal open_question, in_drawer
        if open_question is not None:
            match, answer = open_question
            questions.append(Question(question=match.group(4).strip(), answer=_unindent(answer, INDENT * 3),
                                      created_at=match.group(2), line=int(match.group(1)),
                                      fingerprint=match.group(3)))
            open_question = None
        in_drawer = False

    for line in body:
        question = _LINE_QUESTION_LINE.match(line)
        if question:
            close()
            open_question = (question, [])
            continue
        if open_question is not None:
            if in_drawer:
                if line.strip() == ":END:":
                    in_drawer = False
                else:
                    open_question[1].append(line)
                continue
            if line.strip() == ":ANSWER:":
                in_drawer = True
                continue
            if line.startswith(INDENT * 3) or not line.strip():
                open_question[1].append(line)
                continue
            close()
        item = _DETAIL_ITEM.match(line)
        if item:
            entries.append(DetailLine(line=int(item.group(1)), explanation=""))
            continue
        text = _DETAIL_TEXT.match(line)
        if text and entries:
            entries[-1].explanation = f"{entries[-1].explanation} {text.group(1).strip()}".strip()
    close()
    return entries, questions


def _parse_warning(item: str) -> dict[str, Any]:
    match = _WARNING_ITEM.match(item)
    if match is None:
        return {"code": "warning", "message": item, "section_id": None}
    return {"code": match.group(1).strip() or "warning", "message": match.group(2).strip(),
            "section_id": None}


def _parse_section(heading: str, props: dict[str, str], body: list[str]) -> Section:
    title_match = _SECTION_HEADING.match(heading)
    lines_match = _LINES_VALUE.match(props.get("LINES", ""))
    section_id = props.get("SECTION_ID", "")
    if title_match is None or lines_match is None or not section_id:
        raise DocumentError("a section heading lacks its lines or id")
    return Section(
        id=section_id,
        source_start=int(lines_match.group(1)),
        source_end=int(lines_match.group(2)),
        title=(title_match.group(1) or "").strip(),
        explanation=_unindent(body),
        refreshed_at=props.get("REFRESHED") or None,
    )


def _read_header_keyword(line: str, doc: Document) -> None:
    """Fill in ``doc`` from one ``#+KEYWORD:`` line of the header, if it is one."""
    match = _KEY_PARTS_KEYWORD.match(line)
    if match:
        doc.key_parts = _decode_key_parts(match.group(1).strip())
        return
    for pattern, attr in ((_TITLE_KEYWORD, "file"), (_PROJECT_KEYWORD, "project"), (_KEY_KEYWORD, "key"),
                          (_MODEL_KEYWORD, "model"), (_BLOB_KEYWORD, "blob"),
                          (_CARRIED_KEYWORD, "carried_from")):
        match = pattern.match(line)
        if match:
            setattr(doc, attr, match.group(1).strip())
            return


def _decode_key_parts(text: str) -> dict[str, Any] | None:
    """Return the key inputs in a ``#+KEY_PARTS:`` line, or None when the text is not a JSON object."""
    try:
        value = json.loads(text)
    except ValueError:
        return None
    return value if isinstance(value, dict) else None


def _heading_level(line: str) -> int:
    """Return the level (1 to 4) of an Org heading line, or 0 when the line is not one."""
    for level in (1, 2, 3, 4):
        if line.startswith("*" * level + " "):
            return level
    return 0


def _parse_diagram_question(block: _Block, props: dict[str, str], body: list[str]) -> Question:
    match = _DIAGRAM_QUESTION_HEADING.match(block.heading)
    if match is None:
        raise DocumentError("a question about a diagram lacks its heading")
    return Question(question=match.group(1).strip(), answer=_unindent(body),
                    created_at=props.get("CREATED", ""))


def _with_link_lines(answer: str, lines: list[str]) -> str:
    """Return ANSWER with its diagram link lines after it, as the engine writes an answer."""
    links = "\n".join(lines)
    return "\n\n".join(part for part in (answer, links) if part)


def parse(text: str) -> Document:
    """Read a document written by :func:`render`. Raises :class:`DocumentError` otherwise."""
    doc = Document()
    blocks: list[_Block] = []
    for line in text.replace("\r\n", "\n").split("\n"):
        level = _heading_level(line)
        if level:
            blocks.append(_Block(level=level, heading=line, lines=[]))
        elif blocks:
            blocks[-1].lines.append(line)
        else:
            _read_header_keyword(line, doc)

    section: Section | None = None
    in_changed = False
    question: Question | None = None  # the section question that the blocks below belong to
    node = ""  # the diagram whose node the questions below belong to
    changed: ChangedAnswer | None = None  # the changed answer that the questions below belong to
    # The link lines of each question's diagram nodes, in the order they are written.
    node_links: dict[int, tuple[Question, list[str]]] = {}
    for block in blocks:
        props, body = _split_drawer(block.lines)
        kind = props.get("KIND")
        if block.level == 1:
            section = None
            in_changed = False
            question = None
            node = ""
            changed = None
            if kind == SUMMARY_KIND:
                doc.summary = _unindent(body)
            elif kind == SECTION_KIND:
                section = _parse_section(block.heading, props, body)
                doc.sections.append(section)
            elif kind == WARNINGS_KIND:
                doc.warnings = [_parse_warning(item) for item in _items(body)]
            elif kind == CHANGED_FILES_KIND:
                in_changed = True
                doc.changed_files = _changed_paths(body)
                doc.changed_base = props.get("BASE", "")
            elif kind in {attr for attr, _ in LIST_GROUPS}:
                setattr(doc, kind, _items(body))
            else:
                raise DocumentError(f"unknown heading: {block.heading[:60]!r}")
        elif in_changed:
            if block.level == 2 and block.heading.rstrip() == CHANGED_DIAGRAMS_HEADING:
                continue
            if block.level == 4 and kind == DIAGRAM_QUESTION_KIND and changed is not None:
                changed.followups.append(_parse_diagram_question(block, props, body))
                continue
            if block.level != 3 or kind != CHANGED_ANSWER_KIND:
                raise DocumentError("an entry is not under the changed files list")
            changed = ChangedAnswer(
                title=block.heading[len("*** "):].strip(),
                question=props.get("QUESTION", ""),
                answer=_unindent(body),
                file=props.get("DIAGRAM", ""),
                created_at=props.get("CREATED", ""),
            )
            doc.changed_answers.append(changed)
        else:
            if section is None:
                raise DocumentError("a subsection is not under a section")
            if kind == DETAIL_KIND and block.heading.rstrip() == f"** {DETAIL_TITLE}":
                section.detail, section.line_followups = _parse_detail(body)
                section.detail_fingerprint = props.get("FINGERPRINT", "")
                continue
            if block.level == 3 and kind == DIAGRAM_KIND and question is not None:
                link = _DIAGRAM_NODE_HEADING.match(block.heading)
                if link is None:
                    raise DocumentError("a diagram node lacks its link")
                node = link.group(1)
                question.diagram_followups.setdefault(node, [])
                node_links.setdefault(id(question), (question, []))[1].append(
                    f"Diagram: [[file:{link.group(1)}][{link.group(2)}]]")
                continue
            if block.level == 4 and kind == DIAGRAM_QUESTION_KIND and question is not None and node:
                question.diagram_followups[node].append(_parse_diagram_question(block, props, body))
                continue
            match = _QUESTION_HEADING.match(block.heading)
            if kind != QUESTION_KIND or match is None:
                raise DocumentError("a question is not under a section")
            question = Question(
                question=match.group(1).strip(),
                answer=_unindent(body),
                created_at=props.get("CREATED", ""),
            )
            node = ""
            section.followups.append(question)
    # A question's answer ends with the link lines of its diagram nodes, as the engine stores it.
    for owner, lines in node_links.values():
        owner.answer = _with_link_lines(owner.answer, lines)
    return doc
