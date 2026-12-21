"""Validation of incoming ``explain`` requests.

Everything the frontend sends is untrusted. This module turns a raw JSON
object into an :class:`ExplainRequest` or raises :class:`BadRequest`.
"""

from __future__ import annotations

import os
import re
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from engine.config import (
    DEFAULT_TIMEOUT_S,
    MAX_CONTENT_BYTES,
    MAX_FILE_CHARS,
    MAX_TIMEOUT_S,
    MIN_TIMEOUT_S,
)

ALLOWED_TASKS = ("explain_file", "explain_block", "explain_function", "follow_up", "explain_section",
                 "delete_question", "explain_detail", "explain_detail_section", "follow_up_line",
                 "modify_diagram", "diagram_question", "changed_files", "changed_question",
                 "delete_changed_answer", "delete_diagram_question", "sync_changed", "summarize_questions")
# Replace the questions under one section, or under one line of it, with one question and one answer
# that cover them all. The originals are removed. Claude writes the summary, from the stored questions
# and answers only. "line" is optional: without it, the questions about the whole section are summarised.
SUMMARIZE_QUESTIONS_TASK = "summarize_questions"
# Bring the Changed files list of a saved whole-file explanation up to date with the project's store,
# which is the single source of truth for it. No model call. The client sends it when it shows a saved
# explanation, so the list and its answers are those the store holds now. The source is not read, so
# the request's content may be empty.
SYNC_CHANGED_TASK = "sync_changed"
# Work out the files the branch changed again, from git, and store them in the explanation. No
# model call. The source is not read, so the request's content may be empty.
CHANGED_FILES_TASK = "changed_files"
# A question about the files the branch changed, as a whole. The answer goes under the list, with
# any diagram the answer draws. It is not about one section, so the source is not read either.
CHANGED_QUESTION_TASK = "changed_question"
# Remove one answer under the Changed files list, and its diagram's file. No model call. The answer
# is found by its CREATED time (question_at) and its diagram's file name (diagram, when it has one).
DELETE_CHANGED_ANSWER_TASK = "delete_changed_answer"
# Remove one question about a diagram from under the diagram's node. No model call. The question is
# found by its CREATED time (question_at) and its diagram's file name (diagram).
DELETE_DIAGRAM_QUESTION_TASK = "delete_diagram_question"
DELETE_QUESTION_TASK = "delete_question"  # remove one question from an explanation; no model call
FOLLOW_UP_TASK = "follow_up"
# A question about one line of the target section, written under that line's detail entry.
FOLLOW_UP_LINE_TASK = "follow_up_line"
# Change one diagram of an explanation, as the reader asks. The diagram is named by its file.
MODIFY_DIAGRAM_TASK = "modify_diagram"
# A question about one diagram, answered in text. The diagram is not changed, and the answer is
# written under the diagram's node. The diagram is named by its file, as for MODIFY_DIAGRAM_TASK.
DIAGRAM_QUESTION_TASK = "diagram_question"
_DIAGRAM_NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9-]*\.mmd$")
SECTION_TASK = "explain_section"  # explain one section again, on its own lines
DETAIL_TASK = "explain_detail"  # explain every lines group line by line, in its existing explanation
# The same, for one lines group only: the target must be the group's lines, as the explanation has them.
DETAIL_SECTION_TASK = "explain_detail_section"
MAX_QUESTION_CHARS = 2000
# explain_file and explain_detail always cover the whole file; the client's target is ignored.
WHOLE_FILE_TASK = "explain_file"
_WHOLE_FILE_TASKS = (WHOLE_FILE_TASK, DETAIL_TASK)
# A model name: a CLI alias such as claude-opus-4-6[1m], or provider/model for the API backend, with up
# to two more slashes for a LiteLLM proxy (litellm/openai/gpt-6.1-sol). Each part is checked the same way.
_MODEL_PART = r"[A-Za-z0-9][A-Za-z0-9._\-\[\]]{0,127}"
_MODEL_RE = re.compile(rf"^{_MODEL_PART}(?:/{_MODEL_PART}){{0,2}}$")
# An explanation's cache key (SHA-256 hex). It names a file, so it is checked strictly.
_EXPLANATION_KEY_RE = re.compile(r"^[0-9a-f]{64}$")
# Tasks that change an explanation that already exists, so they need its key.
_KEY_TASKS = (FOLLOW_UP_TASK, FOLLOW_UP_LINE_TASK, SECTION_TASK, DELETE_QUESTION_TASK, DETAIL_TASK,
              DETAIL_SECTION_TASK, MODIFY_DIAGRAM_TASK, DIAGRAM_QUESTION_TASK, CHANGED_FILES_TASK,
              CHANGED_QUESTION_TASK, DELETE_CHANGED_ANSWER_TASK, DELETE_DIAGRAM_QUESTION_TASK,
              SYNC_CHANGED_TASK, SUMMARIZE_QUESTIONS_TASK)


class BadRequest(Exception):
    """The client sent something the engine refuses to process."""

    def __init__(self, message: str, *, request_id: str | None = None, details: dict | None = None):
        super().__init__(message)
        self.message = message
        self.request_id = request_id
        self.details = details or {}


@dataclass(frozen=True)
class Target:
    start_line: int
    end_line: int


@dataclass(frozen=True)
class ExplainRequest:
    id: str
    view: str
    task: str
    project_root: Path
    file: Path
    file_relpath: str
    language: str
    content: str
    target: Target
    point_line: int | None
    symbol: str | None
    explain_language: str
    use_cache: bool
    timeout: float
    model: str | None
    question: str | None = None  # only for FOLLOW_UP_TASK and FOLLOW_UP_LINE_TASK
    # The source line a question is about (only for FOLLOW_UP_LINE_TASK). It is inside the target.
    line: int | None = None
    # The cache key of the explanation a follow-up, section refresh or deletion changes.
    explanation_key: str | None = None
    # The CREATED time of the question or answer to delete (DELETE_QUESTION_TASK and
    # DELETE_CHANGED_ANSWER_TASK).
    question_at: str | None = None
    # The diagram file that a modify_diagram or diagram_question request is about, or that an answer under the list
    # carries when it is deleted (delete_changed_answer), such as checkout-url.mmd.
    diagram: str | None = None


def _require_str(msg: dict, key: str, *, max_len: int, allow_empty: bool = False) -> str:
    value = msg.get(key)
    if not isinstance(value, str):
        raise BadRequest(f"'{key}' must be a string")
    if not allow_empty and not value.strip():
        raise BadRequest(f"'{key}' must not be empty")
    if len(value) > max_len:
        raise BadRequest(f"'{key}' is too long")
    return value


def _require_int(value: Any, name: str) -> int:
    # bool is a subclass of int in Python; reject it explicitly.
    if isinstance(value, bool) or not isinstance(value, int):
        raise BadRequest(f"'{name}' must be an integer")
    return value


def _is_within(root: Path, path: Path) -> bool:
    try:
        return os.path.commonpath([str(root), str(path)]) == str(root)
    except ValueError:  # different drives or mixed absolute/relative
        return False


def parse_target(raw: Any, total_lines: int) -> Target:
    """Validate ``{"start_line": a, "end_line": b}`` against the snapshot size."""
    if not isinstance(raw, dict):
        raise BadRequest("'target' must be an object with start_line and end_line")
    start = _require_int(raw.get("start_line"), "target.start_line")
    end = _require_int(raw.get("end_line"), "target.end_line")
    if not (1 <= start <= end <= total_lines):
        raise BadRequest(
            f"target lines {start}-{end} are outside the source (1-{total_lines})",
            details={"total_lines": total_lines},
        )
    return Target(start_line=start, end_line=end)


def parse_explain(msg: dict) -> ExplainRequest:
    """Build an :class:`ExplainRequest` from a raw ``explain`` message."""
    request_id = msg.get("id") if isinstance(msg.get("id"), str) else None
    try:
        rid = _require_str(msg, "id", max_len=128)
        view = _require_str(msg, "view", max_len=4096)

        task = _require_str(msg, "task", max_len=64)
        if task not in ALLOWED_TASKS:
            raise BadRequest(f"unsupported task '{task}'")

        root_raw = _require_str(msg, "project_root", max_len=4096)
        file_raw = _require_str(msg, "file", max_len=4096)
        if not os.path.isabs(root_raw) or not os.path.isabs(file_raw):
            raise BadRequest("'project_root' and 'file' must be absolute paths")
        project_root = Path(os.path.realpath(root_raw))
        if not project_root.is_dir():
            raise BadRequest("'project_root' is not a directory")
        file_path = Path(os.path.realpath(file_raw))
        if not _is_within(project_root, file_path) or file_path == project_root:
            raise BadRequest("'file' must be inside 'project_root'", details={"reason": "file_outside_project"})

        language = _require_str(msg, "language", max_len=64, allow_empty=True) or "text"

        content = msg.get("content")
        if not isinstance(content, str):
            raise BadRequest("'content' must be a string")
        if len(content.encode("utf-8", errors="replace")) > MAX_CONTENT_BYTES:
            raise BadRequest("'content' is too large", details={"reason": "content_too_large"})
        total_lines = len(content.split("\n"))

        if task in _WHOLE_FILE_TASKS:
            if len(content) > MAX_FILE_CHARS:
                raise BadRequest(
                    "this file is too large to explain in one request; "
                    "explain a block or function instead",
                    details={"reason": "file_too_large", "chars": len(content), "limit": MAX_FILE_CHARS},
                )
            target = Target(start_line=1, end_line=total_lines)
        elif task in (CHANGED_FILES_TASK, CHANGED_QUESTION_TASK, DELETE_CHANGED_ANSWER_TASK,
                      DELETE_DIAGRAM_QUESTION_TASK, SYNC_CHANGED_TASK):
            target = Target(start_line=1, end_line=total_lines)
        else:
            target = parse_target(msg.get("target"), total_lines)

        question = None
        if task in (FOLLOW_UP_TASK, FOLLOW_UP_LINE_TASK, MODIFY_DIAGRAM_TASK, DIAGRAM_QUESTION_TASK,
                    CHANGED_QUESTION_TASK):
            question = _require_str(msg, "question", max_len=MAX_QUESTION_CHARS).strip()

        diagram = None
        if task in (MODIFY_DIAGRAM_TASK, DIAGRAM_QUESTION_TASK, DELETE_DIAGRAM_QUESTION_TASK):
            diagram = _require_str(msg, "diagram", max_len=64).strip()
            if not _DIAGRAM_NAME_RE.match(diagram):
                raise BadRequest("'diagram' is not the file name of a diagram")
        if task == DELETE_CHANGED_ANSWER_TASK and msg.get("diagram"):
            diagram = _require_str(msg, "diagram", max_len=64).strip()
            if not _DIAGRAM_NAME_RE.match(diagram):
                raise BadRequest("'diagram' is not the file name of a diagram")

        line = None
        if task == FOLLOW_UP_LINE_TASK or (task == SUMMARIZE_QUESTIONS_TASK and msg.get("line") is not None):
            line = _require_int(msg.get("line"), "line")
            if not target.start_line <= line <= target.end_line:
                raise BadRequest("'line' must be one of the lines of the target")

        question_at = None
        if task in (DELETE_QUESTION_TASK, DELETE_CHANGED_ANSWER_TASK, DELETE_DIAGRAM_QUESTION_TASK):
            question_at = _require_str(msg, "question_at", max_len=64).strip()

        explanation_key = None
        if task in _KEY_TASKS:
            explanation_key = _require_str(msg, "explanation_key", max_len=64).strip()
            if not _EXPLANATION_KEY_RE.match(explanation_key):
                raise BadRequest("'explanation_key' is not a valid explanation key")

        point_line = msg.get("point_line")
        if point_line is not None:
            point_line = _require_int(point_line, "point_line")
            if not (1 <= point_line <= total_lines):
                point_line = None

        symbol = msg.get("symbol")
        if symbol is not None:
            symbol = _require_str(msg, "symbol", max_len=256)

        explain_language = _require_str(msg, "explain_language", max_len=64)

        use_cache = msg.get("use_cache", True)
        if not isinstance(use_cache, bool):
            raise BadRequest("'use_cache' must be a boolean")

        timeout_raw = msg.get("timeout", DEFAULT_TIMEOUT_S)
        if isinstance(timeout_raw, bool) or not isinstance(timeout_raw, (int, float)):
            raise BadRequest("'timeout' must be a number")
        timeout = min(max(float(timeout_raw), MIN_TIMEOUT_S), MAX_TIMEOUT_S)

        model = msg.get("model")
        if model is not None:
            if not isinstance(model, str) or not _MODEL_RE.match(model):
                raise BadRequest("'model' has an invalid format")

        return ExplainRequest(
            id=rid,
            view=view,
            task=task,
            project_root=project_root,
            file=file_path,
            file_relpath=os.path.relpath(file_path, project_root),
            language=language,
            content=content,
            target=target,
            point_line=point_line,
            symbol=symbol,
            explain_language=explain_language,
            use_cache=use_cache,
            timeout=timeout,
            model=model,
            question=question,
            line=line,
            explanation_key=explanation_key,
            question_at=question_at,
            diagram=diagram,
        )
    except BadRequest as exc:
        if exc.request_id is None:
            exc.request_id = request_id
        raise
