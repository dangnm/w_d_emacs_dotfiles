"""JSON Schema passed to ``claude --json-schema`` for structured explanations."""

from __future__ import annotations

_STRING_LIST = {"type": "array", "items": {"type": "string"}}

# One section's explanation, written again on its own (task "explain_section").
SECTION_EXPLANATION_SCHEMA: dict = {
    "type": "object",
    "properties": {"explanation": {"type": "string"}},
    "required": ["explanation"],
}

# One code link of a diagram: an element of the diagram, and the code behind it. The engine
# checks the file, line and symbol against the project (see engine/orchestrator.py).
_LINK_ITEM: dict = {
    "type": "object",
    "properties": {
        "element": {"type": "string"},
        "file": {"type": "string"},
        "line": {"type": "integer"},
        "symbol": {"type": "string"},
        "number": {"type": "integer"},
    },
    "required": ["element", "file", "line", "symbol", "number"],
}

# One Mermaid diagram in a follow-up answer. The engine checks the source (engine/diagrams.py).
_DIAGRAM_ITEM: dict = {
    "type": "object",
    "properties": {
        "name": {"type": "string"},
        "title": {"type": "string"},
        "mermaid": {"type": "string"},
        "links": {"type": "array", "items": _LINK_ITEM},
    },
    "required": ["name", "title", "mermaid", "links"],
}

# Answer to a question about one section or one line (tasks "follow_up" and "follow_up_line").
# "diagrams" is empty unless the question asks for a diagram.
FOLLOW_UP_SCHEMA: dict = {
    "type": "object",
    "properties": {
        "answer": {"type": "string"},
        "diagrams": {"type": "array", "items": _DIAGRAM_ITEM},
    },
    "required": ["answer", "diagrams"],
}

# One summary of several questions about the same section or line (task "summarize_questions"): one
# question that asks what they asked, and one answer that keeps what their answers said.
SUMMARY_SCHEMA: dict = {
    "type": "object",
    "properties": {
        "question": {"type": "string"},
        "answer": {"type": "string"},
    },
    "required": ["question", "answer"],
}

# Line-by-line explanation of a piece of a lines group (task "explain_detail").
DETAIL_SCHEMA: dict = {
    "type": "object",
    "properties": {
        "lines": {
            "type": "array",
            "items": {
                "type": "object",
                "properties": {
                    "line": {"type": "integer"},
                    "explanation": {"type": "string"},
                },
                "required": ["line", "explanation"],
            },
        },
    },
    "required": ["lines"],
}

EXPLANATION_SCHEMA: dict = {
    "type": "object",
    "properties": {
        "summary": {"type": "string"},
        "sections": {
            "type": "array",
            "items": {
                "type": "object",
                "properties": {
                    "source_start": {"type": "integer"},
                    "source_end": {"type": "integer"},
                    "title": {"type": "string"},
                    "explanation": {"type": "string"},
                },
                "required": ["source_start", "source_end", "title", "explanation"],
            },
        },
        "dependencies": _STRING_LIST,
        "data_flow": _STRING_LIST,
        "notes": _STRING_LIST,
    },
    "required": ["summary", "sections"],
}
