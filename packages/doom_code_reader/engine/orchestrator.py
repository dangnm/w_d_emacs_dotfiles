"""Explain-request pipeline: validate, cache, build context, call Claude, validate output.

The orchestrator is transport-agnostic. It receives an ``emit`` coroutine and
never touches sockets, so the same code is exercised by unit tests and by the
server.
"""

from __future__ import annotations

import asyncio
import logging
import os
import time
import uuid
from types import SimpleNamespace
from collections.abc import Awaitable, Callable
from dataclasses import dataclass, replace
from pathlib import Path
from typing import Any

from engine import archive, carry, changed_store, project_text, protocol, siblings
from engine.cache import ExplanationCache, make_key, read_text
from engine.versions import SOURCE_NAME, Versions, blob_id, head_commit, is_blob
from datetime import datetime, timezone

from engine.changed_files import ChangedFiles, changed_files as branch_changed_files
from engine.claude.cli import build_argv, build_env, dump_schema, locate_claude, run_claude
from engine.api import route as api_route
from engine.api.sandbox import Sandbox
from engine.api.types import ApiError
from engine.claude.session import SessionRef, SessionStore
from engine.config import DETAIL_CHUNK_LINES, DETAIL_CONCURRENCY, ENGINE_VERSION, PROGRESS_INTERVAL_S, EngineConfig
from engine.diagrams import (
    DIAGRAM_SUFFIX,
    Diagram,
    Link,
    carry_links,
    complete_links,
    dropped_link_elements,
    file_link_line,
    flow_problem,
    link_line,
    linked_files,
    normalize_diagrams,
    number_unlabelled_links,
    read_jump_links,
    ready_for_flow,
    ui_label_problem,
    unlinked_file_labels,
    with_links,
)
from engine.context.collector import ContextPackage, collect_context, split_lines
from engine.models.request import (
    CHANGED_FILES_TASK,
    CHANGED_QUESTION_TASK,
    DELETE_CHANGED_ANSWER_TASK,
    DELETE_DIAGRAM_QUESTION_TASK,
    DELETE_QUESTION_TASK,
    DETAIL_SECTION_TASK,
    DETAIL_TASK,
    DIAGRAM_QUESTION_TASK,
    FOLLOW_UP_LINE_TASK,
    FOLLOW_UP_TASK,
    MODIFY_DIAGRAM_TASK,
    SECTION_TASK,
    SUMMARIZE_QUESTIONS_TASK,
    SYNC_CHANGED_TASK,
    WHOLE_FILE_TASK,
    BadRequest,
    ExplainRequest,
    Target,
    parse_explain,
)
from engine.models.response import (
    InvalidResponse,
    detail_fingerprint,
    normalize_answer,
    normalize_detail,
    normalize_output,
    normalize_section_explanation,
    normalize_summary,
    parse_structured,
)
from engine.models.schema import (
    DETAIL_SCHEMA,
    EXPLANATION_SCHEMA,
    FOLLOW_UP_SCHEMA,
    SECTION_EXPLANATION_SCHEMA,
    SUMMARY_SCHEMA,
)
from engine.org import (
    ChangedAnswer,
    DetailLine,
    Document,
    DocumentError,
    Question,
    Section,
    code_text,
    document_from_payload,
    split_links,
    with_link_lines,
)
from engine.org import parse as parse_document
from engine.org import render as render_document
from engine.prompts import build_system_prompt, build_user_prompt, flow_rules, prompt_fingerprint
from engine.requests import REASON_CLIENT, DuplicateRequest, RequestRegistry

log = logging.getLogger(__name__)

Emit = Callable[[dict[str, Any]], Awaitable[None]]

# Bump when the context-building rules change so stale cache entries are ignored.
CONTEXT_VERSION = 1
_MAX_ATTEMPTS = 3
# A model API task may run for many steps while it reads the code, so it gets at least this long.
API_MIN_TIMEOUT_S = 300.0
# A question is sent with the saved explanation it is about. A longer one is cut here.
MAX_EXPLANATION_CHARS = 60_000
# The questions and answers that one summary reads. A summary that would need more is refused, because the
# originals are removed when a summary is made, and a cut-off text would lose what it left out.
MAX_SUMMARY_INPUT_CHARS = 40_000
# A code link is checked by reading its file. A larger file is not read, so its links are dropped.
MAX_LINK_FILE_BYTES = 2_000_000
# The warning kept while the changed files cannot be listed, so that only one is ever there.
CHANGED_FILES_WARNING = "changed_files"


class EngineError(Exception):
    """A failure that should be reported to the client as an ``error`` event."""

    def __init__(self, code: str, message: str, *, retryable: bool = False,
                 details: dict[str, Any] | None = None) -> None:
        super().__init__(message)
        self.code = code
        self.message = message
        self.retryable = retryable
        self.details = details or {}


@dataclass
class _CallResult:
    structured: dict[str, Any]
    session_id: str | None
    resumed: bool
    cost_usd: float | None
    duration_ms: int


@dataclass(frozen=True)
class _Base:
    """The nearest earlier version of a file, that a new version of it is carried over from."""

    path: Path  # the explanation of that version
    doc: Document
    source: str  # the text that explanation was made from
    blob: str  # the content's blob id


# The warning that an explanation carries over from an earlier version (see Orchestrator._carry_forward).
CARRIED_WARNING = "carried"


class Orchestrator:
    def __init__(
        self,
        config: EngineConfig,
        sessions: SessionStore,
        cache: ExplanationCache,
        registry: RequestRegistry,
    ) -> None:
        self._config = config
        self._sessions = sessions
        self._cache = cache
        self._registry = registry
        self._versions = Versions(cache)
        self._env = build_env(dict(os.environ), config.drop_env)

    # -- entry points ------------------------------------------------------

    def accept_explain(self, raw: dict[str, Any], owner: object) -> ExplainRequest | dict[str, Any]:
        """Validate and register a request synchronously, before any task is created.

        Registering here (not inside the task) means a ``cancel`` or a newer
        request for the same view that arrives right after this call is always
        seen. Returns either the accepted request or an ``error`` message.
        """
        request_id = raw.get("id") if isinstance(raw.get("id"), str) else None
        try:
            req = parse_explain(raw)
        except BadRequest as exc:
            return protocol.error(exc.request_id or request_id, "bad_request", exc.message, details=exc.details)
        try:
            self._registry.register(req.id, req.view, req.task, owner)
        except DuplicateRequest:
            return protocol.error(req.id, "bad_request", "request id is already in use")
        return req

    async def run_explain(self, req: ExplainRequest, emit: Emit) -> None:
        """Run an accepted request. Never raises except CancelledError."""
        self._registry.attach(req.id, asyncio.current_task())  # type: ignore[arg-type]
        try:
            reason = self._registry.cancel_reason(req.id)
            if reason is not None:
                # Cancelled (or superseded) before it started running.
                await _safe_emit(emit, protocol.cancelled(req.id, reason))
                return
            await self._run(req, self._noting_versions(req, emit))
        except asyncio.CancelledError:
            reason = self._registry.cancel_reason(req.id) or REASON_CLIENT
            log.info("request %s cancelled (%s)", req.id, reason)
            await _safe_emit(emit, protocol.cancelled(req.id, reason))
            raise
        except EngineError as exc:
            log.info("request %s failed: %s", req.id, exc.code)
            await _safe_emit(emit, protocol.error(req.id, exc.code, exc.message, retryable=exc.retryable,
                                                 details=exc.details))
        except Exception:  # noqa: BLE001 - report instead of killing the connection
            log.exception("internal error while handling request %s", req.id)
            await _safe_emit(emit, protocol.error(req.id, "internal",
                                                 "internal engine error; see engine.log", retryable=False))
        finally:
            self._registry.finish(req.id)

    def _noting_versions(self, req: ExplainRequest, emit: Emit) -> Emit:
        """Return EMIT, which also notes the version of every explanation that a result shows."""
        async def noted(message: dict[str, Any]) -> None:
            if message.get("type") == "result":
                self._note_version(req, message.get("cache_path"))
            await emit(message)
        return noted

    def _note_version(self, req: ExplainRequest, cache_path: Any) -> None:
        """Record the content that an explanation at CACHE_PATH is for, in the file's versions."""
        if not isinstance(cache_path, str) or not cache_path:
            return
        blob = Path(cache_path).parent.name
        if not is_blob(blob):
            return
        try:
            self._versions.record(str(req.project_root), req.file_relpath, blob)
        except Exception:  # noqa: BLE001 - a version note never fails the explanation it belongs to
            log.exception("could not record the version of %s", req.file_relpath)

    async def handle_explain(self, raw: dict[str, Any], emit: Emit, owner: object) -> None:
        """Accept and run one request in the current task (used by tests and simple callers)."""
        accepted = self.accept_explain(raw, owner)
        if isinstance(accepted, dict):
            await _safe_emit(emit, accepted)
            return
        await self.run_explain(accepted, emit)

    def handle_cancel(self, raw: dict[str, Any]) -> dict[str, Any]:
        request_id = raw.get("id")
        active = isinstance(request_id, str) and self._registry.cancel(request_id, REASON_CLIENT)
        return {"type": "cancel_ack", "id": request_id, "active": bool(active)}

    def handle_reset_session(self, raw: dict[str, Any]) -> dict[str, Any]:
        root = raw.get("project_root")
        if not isinstance(root, str) or not os.path.isabs(root):
            return protocol.error(None, "bad_request", "'project_root' must be an absolute path")
        normalized = os.path.realpath(root)
        had = self._sessions.reset(normalized)
        return {"type": "session_reset", "project_root": normalized, "had_session": had}

    def handle_clear_cache(self) -> dict[str, Any]:
        return {"type": "cache_cleared", "removed": self._cache.clear()}

    def handle_export_cache(self, raw: dict[str, Any]) -> dict[str, Any]:
        """Write the saved explanations of a project to a zip file (see engine/archive.py)."""
        request_id = raw.get("id") if isinstance(raw.get("id"), str) else None
        try:
            root = _normalized_root(raw.get("project_root"))
            path = _archive_path(raw.get("path"), must_exist=False)
            result = archive.export_project(self._cache, root, path, when=datetime.now(timezone.utc))
        except EngineError as exc:
            return protocol.error(request_id, exc.code, exc.message)
        except archive.ArchiveError as exc:
            return protocol.error(request_id, "bad_archive", str(exc))
        except OSError as exc:
            log.warning("could not write the export: %s", exc)
            return protocol.error(request_id, "internal", f"could not write the export: {exc}")
        return {
            "type": "cache_exported",
            "project_root": root,
            "path": str(path),
            "explanations": result.explanations,
            "diagrams": result.diagrams,
            "written": result.written,
        }

    def handle_import_cache(self, raw: dict[str, Any]) -> dict[str, Any]:
        """Add the saved explanations of a zip file to a project (see engine/archive.py)."""
        request_id = raw.get("id") if isinstance(raw.get("id"), str) else None
        try:
            root = _normalized_root(raw.get("project_root"))
            path = _archive_path(raw.get("path"), must_exist=True)
            result = archive.import_project(self._cache, root, path)
        except EngineError as exc:
            return protocol.error(request_id, exc.code, exc.message)
        except archive.ArchiveError as exc:
            return protocol.error(request_id, "bad_archive", str(exc))
        except OSError as exc:
            log.warning("could not import the archive: %s", exc)
            return protocol.error(request_id, "internal", f"could not import the archive: {exc}")
        return {
            "type": "cache_imported",
            "project_root": root,
            "path": str(path),
            "explanations": result.explanations,
            "present": result.present,
            "skipped": result.skipped,
            "keys_rebuilt": result.keys_rebuilt,
            "keys_kept": result.keys_kept,
            "diagrams": result.diagrams,
            "answers": result.answers,
            "warnings": result.warnings,
        }

    def status(self) -> dict[str, Any]:
        return {
            "type": "status",
            "engine_version": ENGINE_VERSION,
            "active": self._registry.snapshot(),
            "sessions": self._sessions.snapshot(),
            "cache_entries": self._cache.count(),
        }

    # -- pipeline ----------------------------------------------------------

    async def _run(self, req: ExplainRequest, emit: Emit) -> None:
        if req.task == MODIFY_DIAGRAM_TASK:
            await self._run_modify_diagram(req, emit)
            return
        if req.task == DIAGRAM_QUESTION_TASK:
            await self._run_diagram_question(req, emit)
            return
        if req.task in (FOLLOW_UP_TASK, FOLLOW_UP_LINE_TASK):
            await self._run_follow_up(req, emit)
            return
        if req.task == SECTION_TASK:
            await self._run_section_refresh(req, emit)
            return
        if req.task == DELETE_QUESTION_TASK:
            await self._run_delete_question(req, emit)
            return
        if req.task == SUMMARIZE_QUESTIONS_TASK:
            await self._run_summarize_questions(req, emit)
            return
        if req.task in (DETAIL_TASK, DETAIL_SECTION_TASK):
            await self._run_detail(req, emit)
            return
        if req.task == CHANGED_FILES_TASK:
            await self._run_changed_files(req, emit)
            return
        if req.task == SYNC_CHANGED_TASK:
            await self._run_sync_changed(req, emit)
            return
        if req.task == CHANGED_QUESTION_TASK:
            await self._run_changed_question(req, emit)
            return
        if req.task == DELETE_CHANGED_ANSWER_TASK:
            await self._run_delete_changed_answer(req, emit)
            return
        if req.task == DELETE_DIAGRAM_QUESTION_TASK:
            await self._run_delete_diagram_question(req, emit)
            return
        started = time.monotonic()
        await emit(protocol.progress(req.id, "building_context", 0, 0))
        ctx = collect_context(req)

        system_prompt = build_system_prompt(req.explain_language)
        user_prompt = build_user_prompt(req.task, _prompt_values(req, ctx))
        model = self._model_for(req)
        # An explanation is kept under the content it explains, named by its blob. The same content
        # has the same blob on every branch and commit, so it keeps its explanation there too. An edit
        # is different content, with an explanation of its own.
        blob = blob_id(req.content)
        key = self._explanation_key(req, blob)

        if req.use_cache:
            stored = self._load(req, key)
            if stored is not None:
                log.info("request %s served from cache", req.id)
                path, text, doc = stored
                text, doc = await self._sync_saved(req, path, text, doc)
                await emit(self._result_message(req, ctx, key, path, text, doc, cache_hit=True, session_id=None,
                                                cost_usd=None, duration_ms=0))
                return

        # A new version of a file starts from the nearest earlier version that has an explanation.
        # Its sections that did not change are carried over, and only the rest is explained again.
        base = self._carry_base(req, blob) if req.task == WHOLE_FILE_TASK else None
        if req.use_cache and base is not None:
            made = await self._carry_forward(req, emit, ctx, key, blob, base)
            if made is not None:
                doc, call, cost, duration = made
                path = self._cache.location(str(req.project_root), req.file_relpath, _scope(req),
                                            req.explain_language, key, blob)
                carry.copy_diagrams(self._cache, base.path.parent, path.parent, doc)
                await self._publish(req, emit, ctx, key, path, doc, None, call, cost, duration)
                return

        claude_path = self._claude_path(model)

        lock = self._sessions.lock_for(str(req.project_root))
        if lock.locked():
            self._registry.set_phase(req.id, "queued")
            await emit(protocol.progress(req.id, "queued", _elapsed(started), 0))
        async with lock:
            self._registry.set_phase(req.id, "running")
            call = await self._call_with_progress(req, ctx, system_prompt, user_prompt, model, claude_path,
                                                  emit, started)

        self._registry.set_phase(req.id, "validating")
        await emit(protocol.progress(req.id, "validating", _elapsed(started), 0))
        try:
            payload = normalize_output(
                call.structured,
                total_lines=ctx.total_lines,
                target=req.target,
                snapshot_hash=ctx.snapshot_hash,
            )
        except InvalidResponse as exc:
            raise EngineError("invalid_response", str(exc), retryable=True) from exc

        # The client reads the model from this header to decide whether a saved
        # explanation matches its settings, so it is the request's model, not the CLI's.
        doc = document_from_payload(payload.to_dict(), file=req.file_relpath,
                                    project=str(req.project_root), key=key,
                                    model=self._model_for(req) or "default")
        if ctx.truncated:
            doc.warnings.append({
                "code": "context_truncated",
                "message": "the source context was trimmed to fit; some surrounding code is not shown",
                "section_id": None,
            })
        doc.blob = blob
        doc.key_parts = self._key_parts(req, blob)
        path = self._cache.location(str(req.project_root), req.file_relpath, _scope(req), req.explain_language,
                                    key, blob)
        # A full refresh keeps the questions the reader asked before it, as the sections they belong to. The
        # file is read again here, after the call, so a question added while Claude was working is kept too.
        previous = self._load(req, key)
        lines = split_lines(req.content)
        if previous is not None:
            _carry_questions(previous[2], doc, lines)
            _carry_details(previous[2], doc, lines)
            # The answers that were here are kept, so that their diagram files keep their names.
            doc.changed_answers = list(previous[2].changed_answers)
        elif base is not None:
            # A new version explained in full: the questions and details of the nearest earlier version
            # still apply wherever its lines did not change.
            annotated = carry.annotate(base.doc, split_lines(base.source), lines)
            _carry_questions(annotated, doc, lines)
            _carry_details(annotated, doc, lines)
            carry.copy_diagrams(self._cache, base.path.parent, path.parent, doc)
        await self._publish(req, emit, ctx, key, path, doc, previous, call, call.cost_usd, call.duration_ms)

    async def _publish(self, req: ExplainRequest, emit: Emit, ctx: ContextPackage, key: str, path: Path,
                       doc: Document, previous: tuple[Path, str, Document] | None, call: _CallResult,
                       cost: float | None, duration: int) -> None:
        """Store an explanation made for REQ, give it the list of changed files, and report it."""
        if req.task == WHOLE_FILE_TASK:
            await self._attach_changed_files(req, doc, path)
        text = render_document(doc)
        if doc.sections:
            self._cache.put(path, text)
            if req.task == WHOLE_FILE_TASK:
                # The text the explanation was made from, so that a later version can be carried over.
                self._cache.put(path.parent / SOURCE_NAME, req.content)
            if previous is not None:
                self._forget_diagrams(path.parent, previous[1], text)
        await emit(self._result_message(req, ctx, key, path if path.exists() else None, text, doc,
                                        cache_hit=False, session_id=call.session_id,
                                        session_resumed=call.resumed, cost_usd=cost, duration_ms=duration))

    async def _attach_changed_files(self, req: ExplainRequest, doc: Document, path: Path) -> None:
        """Give DOC the list and the answers of the store of the current commit.

        Git works the list out only when the store has none. Without a commit to store it under, or
        when git cannot compare the branch, the list is left out with a warning.
        """
        root = str(req.project_root)
        head = head_commit(root)
        if head is None:
            _set_changed_files(doc, None)
            return
        found = (await asyncio.to_thread(branch_changed_files, req.project_root)
                 if changed_store.needs_list(self._cache, root, head) else None)
        store = changed_store.list_for(self._cache, root, head, found, refresh=False)
        if store is None:
            _set_changed_files(doc, None)
        elif doc.sections:
            changed_store.pull(self._cache, changed_store.store_dir(self._cache, root, head), path, doc, store)

    def _explanation_key(self, req: ExplainRequest, blob: str) -> str:
        """Return the key of the explanation of REQ for the content BLOB.

        The key holds what changes the answer, and the blob names the content, so the key of one content
        does not depend on the text of any other.
        """
        return make_key(self._key_parts(req, blob))

    def _key_parts(self, req: ExplainRequest, blob: str) -> dict[str, Any]:
        """Return the inputs of the key of REQ's explanation of BLOB, as the key is computed from them.

        They are also stored in the explanation (``#+KEY_PARTS:``), so that an import into another
        project can rebuild the key there, with only ``project_root`` changed (see engine/archive.py).
        """
        return {
            "context_version": CONTEXT_VERSION,
            "task": req.task,
            "blob": blob,
            # A whole-file explanation is keyed by "the whole file", not by its line
            # count, so an edit that adds lines keeps the cached explanation.
            "target": (["whole_file"] if req.task == WHOLE_FILE_TASK
                       else [req.target.start_line, req.target.end_line]),
            "symbol": req.symbol,
            "explain_language": req.explain_language,
            "model": self._model_for(req),
            "project_root": str(req.project_root),
            "file": req.file_relpath,
            "prompt": prompt_fingerprint(req.task),
        }

    def _carry_base(self, req: ExplainRequest, blob: str) -> _Base | None:
        """Return the nearest earlier version of the file that has a whole-file explanation, or None.

        The candidates are the recent working copies, newest first, and then the contents that the
        file had in its commits. A candidate counts only with its own source text and its explanation
        with the request's settings.
        """
        root = str(req.project_root)
        for candidate in self._versions.base_candidates(root, req.file_relpath, blob):
            found = self._cache.locate(root, req.file_relpath, self._explanation_key(req, candidate))
            if found is None:
                continue
            path, text = found
            try:
                doc = parse_document(text)
            except DocumentError:
                continue
            source = read_text(path.parent / SOURCE_NAME)
            if source is None or not doc.sections:
                continue
            return _Base(path=path, doc=doc, source=source, blob=candidate)
        return None

    async def _carry_forward(self, req: ExplainRequest, emit: Emit, ctx: ContextPackage, key: str, blob: str,
                             base: _Base) -> tuple[Document, _CallResult, float | None, int] | None:
        """Make the explanation of REQ's content from BASE: unchanged sections are kept, the rest is explained.

        Each section that the change leaves whole keeps its explanation, questions and detail, at its new
        lines. The lines that no kept section covers are explained again, in pieces of a few dozen lines,
        as sections of their own. Return None when the change is too large for that, so that the file is
        explained in full.
        """
        started = time.monotonic()
        lines = split_lines(req.content)
        remapped = carry.remap(base.doc, split_lines(base.source), lines)
        calls = carry.pieces(carry.uncovered(remapped.sections, len(lines)))
        if not carry.worth_carrying(remapped.sections, len(lines), calls):
            return None
        sections = list(remapped.sections)
        last = _CallResult(structured={}, session_id=None, resumed=False, cost_usd=None, duration_ms=0)
        costs: list[float] = []
        for start, end in calls:
            piece = replace(req, task=SECTION_TASK, target=Target(start_line=start, end_line=end),
                            explanation_key=None)
            _piece_ctx, call = await self._ask_model(piece, emit, SECTION_TASK, SECTION_EXPLANATION_SCHEMA)
            try:
                explanation = normalize_section_explanation(call.structured)
            except InvalidResponse as exc:
                raise EngineError("invalid_response", str(exc), retryable=True) from exc
            sections.append(Section(id=f"{blob[:8]}-c{start}-{end}", source_start=start, source_end=end,
                                    title="", explanation=explanation))
            last = call
            if call.cost_usd is not None:
                costs.append(call.cost_usd)
        doc = Document(
            file=req.file_relpath,
            project=str(req.project_root),
            key=key,
            key_parts=self._key_parts(req, blob),
            model=self._model_for(req) or "default",
            blob=blob,
            carried_from=base.blob,
            summary=base.doc.summary,
            dependencies=list(base.doc.dependencies),
            data_flow=list(base.doc.data_flow),
            notes=list(base.doc.notes),
            sections=sorted(sections, key=lambda section: section.source_start),
            warnings=[*base.doc.warnings, {
                "code": CARRIED_WARNING,
                "message": ("carried over from an earlier version of this file; the summary and the lists are "
                            "from that version, so press g to explain the file in full"),
                "section_id": None,
            }],
        )
        return doc, last, sum(costs) if costs else None, _elapsed(started)

    def _load(self, req: ExplainRequest, key: str) -> tuple[Path, str, Document] | None:
        """Return the file, its Org text and the parsed document for KEY, or None."""
        found = self._cache.locate(str(req.project_root), req.file_relpath, key)
        if found is None:
            return None
        path, text = found
        try:
            return path, text, parse_document(text)
        except DocumentError:
            log.warning("discarding unreadable explanation %s", key[:12])
            return None

    def _locate_section(self, req: ExplainRequest) -> tuple[Path, str, Document, Section]:
        """Return the stored explanation that a follow-up or refresh changes, and its section.

        Raises ``explanation_missing`` when the explanation is no longer cached
        (for example after ``clear_cache``) or no longer has that section.
        """
        stored = self._load(req, req.explanation_key or "")
        if stored is None:
            raise EngineError("explanation_missing",
                              "this explanation is no longer cached; press g to explain the file again")
        path, text, doc = stored
        section = doc.find_section(req.target.start_line, req.target.end_line)
        if section is None:
            raise EngineError("explanation_missing",
                              "that section is no longer in the explanation; press g to explain the file again")
        return path, text, doc, section

    def _edit_section(self, req: ExplainRequest,
                      change: Callable[[Section], None]) -> tuple[Path, str, Document, Section]:
        """Apply CHANGE to the section of the stored explanation, and store the result."""
        path, previous, doc, section = self._locate_section(req)
        change(section)
        text = render_document(doc)
        self._cache.put(path, text)
        self._forget_diagrams(path.parent, previous, text)
        return path, text, doc, section

    def _require_current(self, req: ExplainRequest, doc: Document) -> None:
        """Refuse to change an explanation with content that it was not made for.

        A section is explained from the lines of the file as they are, so a refresh needs the content
        that the explanation was made from. An older explanation is replaced by pressing g.
        """
        if doc.blob and req.content and blob_id(req.content) != doc.blob:
            raise EngineError("explanation_missing",
                              "the file has changed since this explanation was made; press g to explain it again")

    def _write_diagrams(self, req: ExplainRequest, diagrams: list[Diagram], folder: Path) -> list[Diagram]:
        """Store DIAGRAMS in FOLDER, under names that no file there uses.

        Return them with the names they were stored under. They are written before the
        answer is stored, so the answer never links to a file that is missing. When the
        answer is not stored, the caller removes them with :meth:`_discard_diagrams`.
        """
        stored: list[Diagram] = []
        try:
            for diagram in diagrams:
                name = self._cache.free_name_in(folder, diagram.name)
                final = replace(diagram, name=name)
                self._cache.put(folder / final.file_name, final.file_text)
                stored.append(final)
        except OSError as exc:
            self._discard_diagrams(stored, folder)
            raise EngineError("internal", f"could not save a diagram: {exc.strerror or exc}",
                              retryable=True) from exc
        return stored

    def _checked_links(self, req: ExplainRequest, diagrams: list[Diagram]) -> list[Diagram]:
        """Keep the code links whose file, line and symbol hold up against the project.

        A diagram keeps its other links when one is wrong, and the answer is never refused
        for a bad link: a link that cannot be checked is simply not stored.
        """
        checked: list[Diagram] = []
        for diagram in diagrams:
            kept = tuple(link for link in diagram.links if self._link_holds(req, link))
            if len(kept) < len(diagram.links):
                log.info("dropped %d code link(s) that did not match the project",
                         len(diagram.links) - len(kept))
            # Arrows that the answer left without a link get one, after the checks above.
            checked.append(complete_links(replace(diagram, links=kept)))
        return checked

    def _link_holds(self, req: ExplainRequest, link: Link) -> bool:
        """Return True when LINK's file is inside the project or its sibling folder, and its line holds its symbol."""
        root = Path(str(req.project_root)).resolve()
        folders = [root, *_reading_folders(req.project_root)]
        try:
            target = (root / link.file).resolve()
            if not any(target.is_relative_to(folder) for folder in folders) or not target.is_file():
                return False
            if target.stat().st_size > MAX_LINK_FILE_BYTES:
                return False
            lines = target.read_text(encoding="utf-8").split("\n")
        except (OSError, UnicodeDecodeError, ValueError):
            return False
        if not 1 <= link.line <= len(lines):
            return False
        return link.symbol in lines[link.line - 1]

    def _discard_diagrams(self, diagrams: list[Diagram], folder: Path) -> None:
        for diagram in diagrams:
            self._cache.remove_diagram_in(folder, diagram.file_name)

    def _forget_diagrams(self, folder: Path, before: str, after: str) -> None:
        """Remove the diagram files of FOLDER that the old document linked to and the new one does not."""
        for file_name in linked_files(before) - linked_files(after):
            self._cache.remove_diagram_in(folder, file_name)

    async def _ask_model(self, req: ExplainRequest, emit: Emit, task: str,
                         schema: dict[str, Any],
                         extra: dict[str, str] | None = None) -> tuple[ContextPackage, _CallResult]:
        """Run one model call for a section-level task: a question or a section refresh.

        These calls are never served from the explanation cache. They share the
        project's Claude session for the language, so they can use the explanation
        already given. EXTRA holds prompt values that only this task has.
        """
        started = time.monotonic()
        await emit(protocol.progress(req.id, "building_context", 0, 0))
        ctx = collect_context(req)
        system_prompt = build_system_prompt(req.explain_language)
        values = _prompt_values(req, ctx)
        values.update(extra or {})
        user_prompt = build_user_prompt(task, values)
        model = self._model_for(req)
        claude_path = self._claude_path(model)

        lock = self._sessions.lock_for(str(req.project_root))
        if lock.locked():
            self._registry.set_phase(req.id, "queued")
            await emit(protocol.progress(req.id, "queued", _elapsed(started), 0))
        async with lock:
            self._registry.set_phase(req.id, "running")
            call = await self._call_with_progress(req, ctx, system_prompt, user_prompt, model, claude_path,
                                                  emit, started, schema=schema)

        self._registry.set_phase(req.id, "validating")
        await emit(protocol.progress(req.id, "validating", _elapsed(started), 0))
        return ctx, call

    def _sibling_values(self, req: ExplainRequest) -> dict[str, str]:
        """Return the prompt value about the projects beside this one, and what they saved about their changes."""
        return {"siblings": siblings.prompt_block(self._cache, Path(str(req.project_root)))}

    def _listed_changed_files(self, root: str) -> frozenset[str]:
        """Return the files of the Changed files list at the project's current commit, or none when it is not listed."""
        head = head_commit(root)
        store = changed_store.load(self._cache, root, head) if head else None
        return frozenset(store.changed_files or ()) if store else frozenset()

    async def _ask_flow(self, req: ExplainRequest, emit: Emit, task: str, schema: dict[str, Any],
                        values: dict[str, str], pick: Callable[[dict[str, Any]], list[Diagram]],
                        check: Callable[[dict[str, Any], list[Diagram]], tuple[str | None, str | None]],
                        ) -> tuple[ContextPackage, _CallResult, list[Diagram], str | None, str | None]:
        """Ask the model for an answer whose diagram follows its rules, and ask once more when it does not.

        PICK turns the model's structured answer into the diagrams that would be kept. CHECK returns
        what the answer gets wrong, as two problems: a fatal one means the diagram must not be kept, and
        a minor one means it is kept with the problem reported. When either is found, the model is asked
        once more and told which. The second answer stands either way, and it is dropped when its fatal
        problem is still there. The problems of the answer that stands are returned, so that the answer
        can say why.
        """
        ctx, call = await self._ask_model(req, emit, task, schema, extra=values)
        diagrams = pick(call.structured)
        fatal, minor = check(call.structured, diagrams)
        if fatal is None and minor is None:
            return ctx, call, diagrams, None, None
        problems = "; ".join(problem for problem in (fatal, minor) if problem)
        ctx, call = await self._ask_model(req, emit, task, schema,
                                          extra={**values, "retry_note": _retry_note(problems)})
        diagrams = pick(call.structured)
        fatal, minor = check(call.structured, diagrams)
        return ctx, call, ([] if fatal else diagrams), fatal, minor

    async def _run_modify_diagram(self, req: ExplainRequest, emit: Emit) -> None:
        """Change one diagram of an explanation, as the reader asks, and record the question.

        A diagram that a section question shows belongs to that section, and the change is
        recorded as a question of the section. A diagram under the Changed files list is changed
        in its folder, and the change is recorded in the list's store, nested under the diagram.
        A diagram under the list must follow the flow rules: when it does not, the model is asked once more.
        The new diagram then replaces the diagram file in place.
        The file it replaces is kept beside it as <name>.previous.mmd. When the answer gives
        no valid diagram, the file is left as it was, and the answer is still recorded.
        """
        stored = self._load(req, req.explanation_key or "")
        if stored is None:
            raise EngineError("explanation_missing",
                              "this explanation is no longer cached; press g to explain the file again")
        path, _text, doc = stored
        file_name = req.diagram or ""
        section = _section_linking(doc, file_name)
        owner_answer = None
        if section is None:
            owner_answer = next((a for a in doc.changed_answers if a.file == file_name), None)
        if section is None and owner_answer is None:
            raise EngineError("explanation_missing", "that diagram is no longer in the explanation")
        diagram_path = path.parent / file_name
        try:
            old_text = diagram_path.read_text(encoding="utf-8")
        except OSError as exc:
            raise EngineError("explanation_missing", "the diagram file is no longer there") from exc
        ask_req = req
        if section is not None:
            ask_req = replace(req, target=Target(start_line=section.source_start, end_line=section.source_end))
        # A diagram under the list is the flow of the change. It is checked against the flow rules, its links
        # that the change left alone are carried over from the diagram it replaces, and a box that names a
        # file must have a link. A diagram of a section is not checked.
        flow = section is None
        stem = file_name[: -len(DIAGRAM_SUFFIX)]
        previous = read_jump_links(old_text)
        listed = self._listed_changed_files(str(req.project_root)) if flow else frozenset()

        found = _text_finder(str(req.project_root))

        def pick(structured: dict[str, Any]) -> list[Diagram]:
            prepared = number_unlabelled_links(structured) if flow else structured
            kept = [replace(item, name=stem) for item in normalize_diagrams(prepared)[:1]]
            if flow:
                kept = [carry_links(ready_for_flow(item), previous) for item in kept]
            return self._checked_links(ask_req, kept)

        def check(structured: dict[str, Any], diagrams: list[Diagram]) -> tuple[str | None, str | None]:
            if not flow:
                return None, None
            gaps = [_link_problems(structured, diagrams), _label_problems(diagrams, found)]
            return _flow_problem_of(diagrams, listed, False), "; ".join(gap for gap in gaps if gap) or None

        ctx, call, diagrams, fatal, minor = await self._ask_flow(
            ask_req, emit, MODIFY_DIAGRAM_TASK, FOLLOW_UP_SCHEMA,
            {**_modify_values(req, old_text, flow=flow), **self._sibling_values(req)}, pick, check)
        try:
            answer = normalize_answer(call.structured)
        except InvalidResponse as exc:
            raise EngineError("invalid_response", str(exc), retryable=True) from exc
        if fatal:
            answer = f"{answer}\n\n{_unchanged_diagram_note(fatal)}"
        elif minor:
            answer = f"{answer}\n\n{_gaps_note(minor)}"

        if section is not None:
            entry = Question(question=req.question or "", answer=with_links(answer, diagrams),
                             created_at=_timestamp(), line=None, fingerprint="")

            def add(target: Section) -> None:
                target.followups.append(entry)

            path, text, updated, _section = self._edit_section(ask_req, add)
            if diagrams:
                self._cache.put(path.parent / f"{stem}.previous.mmd", old_text)
                self._cache.put(diagram_path, diagrams[0].file_text)
        else:
            # Under the list, the node of the diagram already links it, so the answer has no link. The
            # new diagram is written to the store, and this explanation takes it from there.
            entry = Question(question=req.question or "", answer=answer,
                             created_at=_timestamp(), line=None, fingerprint="")
            path, text, updated = self._change_changed_answer(
                req, file_name, lambda held: held.followups.append(entry),
                diagram=diagrams[0].file_text if diagrams else None)
        await emit(self._followup_message(ask_req, ctx, entry, call, path, text, updated, diagrams))

    async def _run_diagram_question(self, req: ExplainRequest, emit: Emit) -> None:
        """Answer one question about a diagram in text, and write the answer under its node.

        The diagram itself is not changed. Its node is under the section question that shows it,
        or under its answer under the Changed files list. A diagram under the list has its question
        written to the list's store first, and then pulled into this explanation, so the other
        explanations of the same commit take it the next time they work the list out.
        """
        stored = self._load(req, req.explanation_key or "")
        if stored is None:
            raise EngineError("explanation_missing",
                              "this explanation is no longer cached; press g to explain the file again")
        path, _text, doc = stored
        owner = _diagram_owner(doc, req.diagram or "")
        if owner is None:
            raise EngineError("explanation_missing", "that diagram is no longer in the explanation")
        section, _changed = owner
        diagram_path = path.parent / (req.diagram or "")
        try:
            old_text = diagram_path.read_text(encoding="utf-8")
        except OSError as exc:
            raise EngineError("explanation_missing", "the diagram file is no longer there") from exc
        ask_req = req
        if section is not None:
            ask_req = replace(req, target=Target(start_line=section.source_start, end_line=section.source_end))
        ctx, call = await self._ask_model(ask_req, emit, DIAGRAM_QUESTION_TASK, FOLLOW_UP_SCHEMA,
                                          extra={**_modify_values(req, old_text), **self._sibling_values(req)})
        try:
            answer = normalize_answer(call.structured)
        except InvalidResponse as exc:
            raise EngineError("invalid_response", str(exc), retryable=True) from exc
        entry = Question(question=req.question or "", answer=answer, created_at=_timestamp())
        file_name = req.diagram or ""

        if section is not None:
            def add(target: Section) -> None:
                for question in target.followups:
                    if file_name in linked_files(question.answer):
                        question.diagram_followups.setdefault(file_name, []).append(entry)
                        return
                raise EngineError("explanation_missing", "that diagram is no longer in the explanation")

            path, text, updated, _section = self._edit_section(ask_req, add)
        else:
            path, text, updated = self._add_to_changed_answer(req, file_name, entry)
        await emit(self._followup_message(ask_req, ctx, entry, call, path, text, updated, []))

    def _add_to_changed_answer(self, req: ExplainRequest, file_name: str,
                               entry: Question) -> tuple[Path, str, Document]:
        """Record ENTRY under the answer of the Changed files list whose diagram is FILE_NAME."""
        return self._change_changed_answer(req, file_name, lambda held: held.followups.append(entry))

    def _change_changed_answer(self, req: ExplainRequest, file_name: str,
                               change: Callable[[ChangedAnswer], None],
                               diagram: str | None = None) -> tuple[Path, str, Document]:
        """Apply CHANGE to the answer of the Changed files list whose diagram is FILE_NAME.

        The change is made in the list's store first, and then pulled into this explanation. When
        DIAGRAM is given, the answer's diagram in the store is made that text first. Other explanations
        of the same commit show the store's change when they are next shown. Returns the explanation's
        path, its new text and its document.
        """
        root = str(req.project_root)
        head = head_commit(root)
        store = changed_store.load(self._cache, root, head) if head else None
        reloaded = self._load(req, req.explanation_key or "")
        if store is None or head is None or reloaded is None:
            raise EngineError("explanation_missing",
                              "the changed files are no longer listed; press D first")
        path, _text, updated = reloaded
        # Read again after the model ran: the answer may have been deleted meanwhile.
        owner_answer = next((a for a in updated.changed_answers if a.file == file_name), None)
        held = None
        if owner_answer is not None:
            key = changed_store.answer_key(owner_answer)
            held = next((a for a in store.changed_answers if changed_store.answer_key(a) == key), None)
        if held is None:
            raise EngineError("explanation_missing", "that answer is no longer under the changed files list")
        change(held)
        store_folder = changed_store.store_dir(self._cache, root, head)
        if diagram is not None and held.file:
            _replace_stored_diagram(self._cache, store_folder, held.file, diagram)
        changed_store.save(self._cache, root, head, store)
        changed_store.pull(self._cache, store_folder, path, updated, store)
        text = render_document(updated)
        self._cache.put(path, text)
        return path, text, updated

    async def _run_follow_up(self, req: ExplainRequest, emit: Emit) -> None:
        """Answer one question about a section, or about one line of it, and store the answer.

        A question about the section is written after the section's detail explanation. A
        question about a line is written under that line's detail entry. Either way the answer
        is a nested heading, so the reader can fold it away.
        """
        stored_path, _text, _doc, section = self._locate_section(req)  # fail before a model call when it is gone
        lines = split_lines(req.content)
        extra = _line_question_values(req, section, lines) if req.line is not None else None
        ctx, call = await self._ask_model(req, emit, req.task, FOLLOW_UP_SCHEMA, extra=extra)
        try:
            answer = normalize_answer(call.structured)
        except InvalidResponse as exc:
            raise EngineError("invalid_response", str(exc), retryable=True) from exc
        folder = stored_path.parent
        diagrams = self._write_diagrams(req, self._checked_links(req, normalize_diagrams(call.structured)), folder)

        fingerprint = detail_fingerprint(lines, req.line, req.line) if req.line is not None else ""
        entry = Question(question=req.question or "", answer=with_links(answer, diagrams),
                         created_at=_timestamp(), line=req.line, fingerprint=fingerprint)

        def add(target: Section) -> None:
            (target.followups if entry.line is None else target.line_followups).append(entry)

        try:
            path, text, doc, _section = self._edit_section(req, add)
        except Exception:
            self._discard_diagrams(diagrams, folder)
            raise
        await emit(self._followup_message(req, ctx, entry, call, path, text, doc, diagrams))

    async def _run_section_refresh(self, req: ExplainRequest, emit: Emit) -> None:
        """Explain one section's lines again, and make that the section's explanation.

        Only the section changes. Its old questions are removed, because they were
        asked about the text that is being replaced. A full refresh (use_cache
        false) of the whole explanation replaces every section.
        """
        _path, _text, stored_doc, _section = self._locate_section(req)
        self._require_current(req, stored_doc)
        ctx, call = await self._ask_model(req, emit, SECTION_TASK, SECTION_EXPLANATION_SCHEMA)
        try:
            explanation = normalize_section_explanation(call.structured)
        except InvalidResponse as exc:
            raise EngineError("invalid_response", str(exc), retryable=True) from exc

        refreshed_at = _timestamp()

        def reset(section: Section) -> None:
            section.explanation = explanation
            section.followups = []
            section.line_followups = []
            section.refreshed_at = refreshed_at

        path, text, doc, section = self._edit_section(req, reset)
        await emit(self._section_message(req, ctx, section, call, path, text, doc))

    async def _run_delete_question(self, req: ExplainRequest, emit: Emit) -> None:
        """Remove one question from its section in the stored explanation. No model call is made.

        The question is found by its CREATED time. When it is no longer there, nothing
        is written and the request fails with ``explanation_missing``.
        """
        def drop(section: Section) -> None:
            for questions in (section.followups, section.line_followups):
                for index, entry in enumerate(questions):
                    if entry.created_at == req.question_at:
                        del questions[index]
                        return
            raise EngineError("explanation_missing", "that question is no longer in the explanation")

        path, text, doc, _section = self._edit_section(req, drop)
        await emit(self._delete_message(req, path, text, doc))

    async def _run_summarize_questions(self, req: ExplainRequest, emit: Emit) -> None:
        """Replace the questions under one section, or under one line of it, with one question and one answer.

        Claude writes the summary from the questions and answers as they are stored, and the originals
        are removed. The diagrams the answers show are kept: the summary's answer links them, and the
        questions asked about those diagrams stay under them. Nothing else of the originals is kept, so
        the summary's question and answer have to carry what they said. The prompt asks Claude not to
        search the project; the call keeps the read-only tools that every call has, so that is a request,
        not a limit.
        """
        _path, _text, _doc, section = self._locate_section(req)  # fail before a model call when it is gone
        if req.line is None:
            originals = list(section.followups)
            scope = f"lines {section.source_start}-{section.source_end}"
        else:
            originals = [entry for entry in section.line_followups if entry.line == req.line]
            scope = f"line {req.line}"
        if len(originals) < 2:
            raise EngineError("bad_request", "there are fewer than two questions to summarise here")
        source = _questions_text(originals)
        if len(source) > MAX_SUMMARY_INPUT_CHARS:
            raise EngineError("bad_request",
                              f"these questions are too long to summarise in one call ({len(source)} characters, "
                              f"the limit is {MAX_SUMMARY_INPUT_CHARS}), so nothing was changed")

        user_prompt = build_user_prompt(SUMMARIZE_QUESTIONS_TASK, {
            "file": req.file_relpath,
            "language": req.language,
            "scope": scope,
            "count": str(len(originals)),
            "explanation": _summary_context(section, req.line),
            "questions": source,
        })
        system_prompt = build_system_prompt(req.explain_language)
        model = self._model_for(req)
        claude_path = self._claude_path(model)
        # A fresh call: it does not join the project's question session, so the session that answers
        # questions is left as it is.
        call = await self._call_with_progress(req, None, system_prompt, user_prompt, model, claude_path, emit,
                                              time.monotonic(), schema=SUMMARY_SCHEMA, fresh=True)
        try:
            question, answer = normalize_summary(call.structured)
        except InvalidResponse as exc:
            raise EngineError("invalid_response", str(exc), retryable=True) from exc

        # The diagrams the originals show, once each, with their titles, and the questions asked about them.
        links: list[tuple[str, str]] = []
        followups: dict[str, list[Question]] = {}
        for entry in originals:
            _body, found = split_links(entry.answer)
            for file_name, title in found:
                if file_name not in {kept for kept, _title in links}:
                    links.append((file_name, title))
            for file_name, items in entry.diagram_followups.items():
                followups.setdefault(file_name, []).extend(items)
        if links:
            answer = with_link_lines(answer, [file_link_line(file_name, title) for file_name, title in links])

        # The summary takes the place of the first original, and keeps the line and its fingerprint, so that
        # a full refresh carries it over like any other question about that line.
        summary = Question(question=question, answer=answer, created_at=_timestamp(), line=req.line,
                           fingerprint=originals[-1].fingerprint, diagram_followups=followups)
        created = {entry.created_at for entry in originals}

        def replace(target: Section) -> None:
            questions = target.followups if req.line is None else target.line_followups
            found = [index for index, entry in enumerate(questions) if entry.created_at in created]
            if len(found) != len(originals):
                raise EngineError("explanation_missing",
                                  "some of these questions are no longer in the explanation; nothing was changed")
            questions[:] = [entry for entry in questions if entry.created_at not in created]
            questions.insert(found[0], summary)

        path, text, doc, _section = self._edit_section(req, replace)
        await emit(self._summary_message(req, path, text, doc, summary, len(originals), call))

    async def _run_delete_diagram_question(self, req: ExplainRequest, emit: Emit) -> None:
        """Remove one question about a diagram from under the diagram's node. No model call is made.

        The question is found by its CREATED time and its diagram's file name. One under a section
        question is removed from the explanation. One under an answer of the Changed files list is
        removed from the list's store first, so that no explanation brings it back, and then from
        this explanation. When the question is not there, nothing is written and the request fails
        with ``explanation_missing``.
        """
        stored = self._load(req, req.explanation_key or "")
        if stored is None:
            raise EngineError("explanation_missing",
                              "this explanation is no longer cached; press g to explain the file again")
        path, _previous, doc = stored
        file_name = req.diagram or ""
        for section in doc.sections:
            for question in section.followups:
                entries = question.diagram_followups.get(file_name)
                if entries and _drop_entry(entries, req.question_at):
                    if not entries:
                        del question.diagram_followups[file_name]
                    text = render_document(doc)
                    self._cache.put(path, text)
                    await emit(self._delete_message(req, path, text, doc, task=DELETE_DIAGRAM_QUESTION_TASK))
                    return
        if not any(answer.file == file_name for answer in doc.changed_answers):
            raise EngineError("explanation_missing", "that question is no longer in the explanation")

        def drop(held: ChangedAnswer) -> None:
            if not _drop_entry(held.followups, req.question_at):
                raise EngineError("explanation_missing", "that question is no longer in the explanation")

        path, text, updated = self._change_changed_answer(req, file_name, drop)
        await emit(self._delete_message(req, path, text, updated, task=DELETE_DIAGRAM_QUESTION_TASK))

    async def _run_delete_changed_answer(self, req: ExplainRequest, emit: Emit) -> None:
        """Remove one answer from under the Changed files list, with its diagram's file. No model call.

        The answer is found by its CREATED time and its diagram's file name ("" for an answer
        without a diagram). The answer goes from the project's store first, so that no explanation
        brings it back. It also goes from the other explanations, and its diagram files go when no
        answer still links to them. When the answer is not there, nothing is written and the request
        fails with ``explanation_missing``.
        """
        stored = self._load(req, req.explanation_key or "")
        if stored is None:
            raise EngineError("explanation_missing",
                              "this explanation is no longer cached; press g to explain the file again")
        path, previous, doc = stored
        wanted = req.diagram or ""
        for index, answer in enumerate(doc.changed_answers):
            if answer.created_at == req.question_at and answer.file == wanted:
                removed = doc.changed_answers.pop(index)
                break
        else:
            raise EngineError("explanation_missing", "that answer is no longer under the changed files list")
        root = str(req.project_root)
        head = head_commit(root)
        key = changed_store.answer_key(removed)
        if head is not None and changed_store.forget_from_store(self._cache, root, head, key):
            # This explanation takes the store's answers again, which drops the copy that was removed.
            store = changed_store.load(self._cache, root, head)
            if store is not None:
                changed_store.pull(self._cache, changed_store.store_dir(self._cache, root, head), path, doc, store)
        text = render_document(doc)
        self._cache.put(path, text)
        self._forget_diagrams(path.parent, previous, text)
        changed_store.forget_in_others(self._cache, root, path, key)
        await emit(self._delete_message(req, path, text, doc, task=DELETE_CHANGED_ANSWER_TASK))

    async def _run_detail(self, req: ExplainRequest, emit: Emit) -> None:
        """Explain every lines group of a saved explanation line by line.

        Each group is cut into pieces of a few dozen lines, and each piece is one model
        call. The calls run a few at a time, and each one starts a new Claude session,
        so none of them adds to the session that answers questions. The saved
        explanation changes only when every call has succeeded.
        """
        stored = self._load(req, req.explanation_key or "")
        if stored is None:
            raise EngineError("explanation_missing",
                              "this explanation is no longer cached; press g to explain the file again")
        _path, _text, doc = stored
        self._require_current(req, doc)
        lines = split_lines(req.content)
        pieces = _detail_pieces(doc, len(lines))
        if req.task == DETAIL_SECTION_TASK:
            # Only the lines group named by the target is explained; the others keep their detail.
            group = (req.target.start_line, req.target.end_line)
            pieces = [piece for piece in pieces if (piece.group_start, piece.group_end) == group]
            if not pieces:
                raise EngineError("explanation_missing",
                                  "this section is not in the saved explanation; press g to explain the file again")
        model = self._model_for(req)
        claude_path = self._claude_path(model) if pieces else None
        system_prompt = build_system_prompt(req.explain_language)
        started = time.monotonic()
        finished = {"count": 0}
        chars: dict[int, int] = {}
        semaphore = asyncio.Semaphore(DETAIL_CONCURRENCY)

        def steps() -> dict[str, int]:
            return {"done": finished["count"], "total": len(pieces)}

        async def ticker() -> None:
            while True:
                await asyncio.sleep(PROGRESS_INTERVAL_S)
                await _safe_emit(emit, protocol.progress(req.id, "running", _elapsed(started),
                                                         sum(chars.values()), steps=steps()))

        async def explain_piece(index: int, piece: _Piece) -> tuple[list[DetailLine], _CallResult]:
            sub = replace(req, target=Target(start_line=piece.start, end_line=piece.end))
            # The lines group's saved explanation tells the model what the whole block is for.
            section = doc.find_section(piece.group_start, piece.group_end)
            group_note = (section.explanation if section else "").strip() or "(none)"
            async with semaphore:
                ctx = collect_context(sub)
                values = {**_prompt_values(sub, ctx), "section_explanation": group_note}
                user_prompt = build_user_prompt(DETAIL_TASK, values)

                def on_progress(state: Any) -> None:
                    chars[index] = state.output_chars

                call = await self._call_model(sub, system_prompt, user_prompt, model, claude_path, on_progress,
                                              schema=DETAIL_SCHEMA, fresh=True)
            finished["count"] += 1
            try:
                entries = normalize_detail(call.structured, start=piece.start, end=piece.end, lines=lines)
            except InvalidResponse as exc:
                raise EngineError("invalid_response", str(exc), retryable=True) from exc
            return [DetailLine(line=e["line"], explanation=e["explanation"]) for e in entries], call

        await emit(protocol.progress(req.id, "running", 0, 0, steps=steps()))
        ticking = asyncio.create_task(ticker())
        tasks = [asyncio.create_task(explain_piece(index, piece)) for index, piece in enumerate(pieces)]
        try:
            outcomes = await asyncio.gather(*tasks)
        except BaseException:
            # One failed or cancelled piece ends the request, so the others must not go on.
            for task in tasks:
                task.cancel()
            await asyncio.gather(*tasks, return_exceptions=True)
            raise
        finally:
            ticking.cancel()

        self._registry.set_phase(req.id, "validating")
        await emit(protocol.progress(req.id, "validating", _elapsed(started), sum(chars.values()), steps=steps()))
        # A whole-file detail takes the changed files from the project's store, and works them out only
        # when the store has no list yet. Git runs before the file is read again, because it is a wait too.
        root = str(req.project_root)
        whole = req.task == DETAIL_TASK
        head = head_commit(root)
        found = (await asyncio.to_thread(branch_changed_files, req.project_root)
                 if whole and head is not None and changed_store.needs_list(self._cache, root, head) else None)
        # The file is read again here, so a question or a refresh made meanwhile is kept.
        fresh = self._load(req, req.explanation_key or "")
        if fresh is None:
            raise EngineError("explanation_missing",
                              "this explanation was cleared while it was explained; press g to explain the file again")
        path, _text, current = fresh
        if whole:
            store = changed_store.list_for(self._cache, root, head, found, refresh=False) if head else None
            if store is not None:
                changed_store.pull(self._cache, changed_store.store_dir(self._cache, root, head), path, current,
                                   store)
            elif current.changed_files is None:
                _set_changed_files(current, None)
        by_group: dict[tuple[int, int], list[DetailLine]] = {}
        for piece, (entries, _call) in zip(pieces, outcomes):
            by_group.setdefault((piece.group_start, piece.group_end), []).extend(entries)
        for (start, end), entries in by_group.items():
            section = current.find_section(start, end)
            if section is not None:
                section.detail = sorted(entries, key=lambda entry: entry.line)
                section.detail_fingerprint = detail_fingerprint(lines, start, end)
        text = render_document(current)
        self._cache.put(path, text)
        costs = [call.cost_usd for _entries, call in outcomes if call.cost_usd is not None]
        await emit(self._detail_message(req, path, text, current,
                                        cost_usd=sum(costs) if costs else None,
                                        duration_ms=_elapsed(started)))

    async def _run_sync_changed(self, req: ExplainRequest, emit: Emit) -> None:
        """Bring a saved explanation's Changed files list up to date with the project's store, and show it.

        No model is called, and the source is not read.
        """
        stored = self._load(req, req.explanation_key or "")
        if stored is None:
            raise EngineError("explanation_missing",
                              "this explanation is no longer cached; press g to explain the file again")
        path, text, doc = stored
        text, doc = await self._sync_saved(req, path, text, doc)
        await emit(self._detail_message(req, path, text, doc, cost_usd=None, duration_ms=0))

    async def _sync_saved(self, req: ExplainRequest, path: Path, text: str,
                          doc: Document) -> tuple[str, Document]:
        """Give the saved explanation DOC the Changed files list and answers of the project's store, in place.

        The store is the single source of truth, so a saved whole-file explanation takes them whenever it
        is shown. Git works the list out only when the store has none. Nothing is wiped when the store has
        no list or the commit is unknown. Return the explanation's text, which is written to its file only
        when the store changed it.
        """
        if not path.name.startswith(_WHOLE_FILE_PREFIX) or not doc.sections:
            return text, doc
        root = str(req.project_root)
        head = head_commit(root)
        if head is None:
            return text, doc
        found = (await asyncio.to_thread(branch_changed_files, req.project_root)
                 if changed_store.needs_list(self._cache, root, head) else None)
        store = changed_store.list_for(self._cache, root, head, found, refresh=False)
        if store is None:
            return text, doc
        changed_store.pull(self._cache, changed_store.store_dir(self._cache, root, head), path, doc, store)
        updated = render_document(doc)
        if updated != text:
            self._cache.put(path, updated)
        return updated, doc

    async def _run_changed_files(self, req: ExplainRequest, emit: Emit) -> None:
        """Work out the changed files again, from git, into the project's store, and show them here.

        No model is called. The store's list is replaced even when it is there already, which is how
        the reader refreshes it. The other explanations take the new list when they are next worked out.
        """
        root = str(req.project_root)
        found = await asyncio.to_thread(branch_changed_files, req.project_root)
        # Read again after git ran, so a question asked meanwhile is kept.
        stored = self._load(req, req.explanation_key or "")
        if stored is None:
            raise EngineError("explanation_missing",
                              "this explanation is no longer cached; press g to explain the file again")
        path, _text, doc = stored
        head = head_commit(root)
        store = changed_store.list_for(self._cache, root, head, found, refresh=True) if head else None
        if store is None or head is None:
            _set_changed_files(doc, None)
        else:
            changed_store.pull(self._cache, changed_store.store_dir(self._cache, root, head), path, doc, store)
        text = render_document(doc)
        self._cache.put(path, text)
        await emit(self._detail_message(req, path, text, doc, cost_usd=None, duration_ms=0))

    def _detail_message(self, req: ExplainRequest, path: Path, text: str, doc: Document, *,
                        cost_usd: float | None, duration_ms: int) -> dict[str, Any]:
        return {
            "type": "result",
            "id": req.id,
            "view": req.view,
            "task": req.task,
            "file": req.file_relpath,
            "explain_language": req.explain_language,
            "target": {"start_line": req.target.start_line, "end_line": req.target.end_line},
            "explanation_key": req.explanation_key,
            "cache_path": str(path),
            "document": text,
            "sections": _section_dicts(doc),
            "session_id": None,
            "session_resumed": None,
            "cost_usd": cost_usd,
            "duration_ms": duration_ms,
        }

    def _delete_message(self, req: ExplainRequest, path: Path, text: str, doc: Document,
                        task: str = DELETE_QUESTION_TASK) -> dict[str, Any]:
        return {
            "type": "result",
            "id": req.id,
            "view": req.view,
            "task": task,
            "file": req.file_relpath,
            "explain_language": req.explain_language,
            "target": {"start_line": req.target.start_line, "end_line": req.target.end_line},
            "explanation_key": req.explanation_key,
            "question_at": req.question_at,
            "cache_path": str(path),
            "document": text,
            "sections": _section_dicts(doc),
        }

    def _summary_message(self, req: ExplainRequest, path: Path, text: str, doc: Document, summary: Question,
                         removed: int, call: _CallResult) -> dict[str, Any]:
        return {
            "type": "result",
            "id": req.id,
            "view": req.view,
            "task": SUMMARIZE_QUESTIONS_TASK,
            "file": req.file_relpath,
            "explain_language": req.explain_language,
            "target": {"start_line": req.target.start_line, "end_line": req.target.end_line},
            "explanation_key": req.explanation_key,
            "line": req.line,
            "cache_path": str(path),
            "question": summary.question,
            "answer": summary.answer,
            "created_at": summary.created_at,
            "removed": removed,
            "document": text,
            "sections": _section_dicts(doc),
            "cost_usd": call.cost_usd,
            "duration_ms": call.duration_ms,
        }

    def _section_message(self, req: ExplainRequest, ctx: ContextPackage, section: Section,
                         call: _CallResult, path: Path, text: str, doc: Document) -> dict[str, Any]:
        return {
            "type": "result",
            "id": req.id,
            "view": req.view,
            "task": SECTION_TASK,
            "file": req.file_relpath,
            "snapshot_hash": ctx.snapshot_hash,
            "explain_language": req.explain_language,
            "target": {"start_line": req.target.start_line, "end_line": req.target.end_line},
            "explanation_key": req.explanation_key,
            "cache_path": str(path),
            "explanation": section.explanation,
            "created_at": section.refreshed_at,
            "document": text,
            "sections": _section_dicts(doc),
            "session_id": call.session_id,
            "session_resumed": call.resumed,
            "cost_usd": call.cost_usd,
            "duration_ms": call.duration_ms,
        }

    async def _run_changed_question(self, req: ExplainRequest, emit: Emit) -> None:
        """Answer a question about the files the branch changed, and keep the answer with the store.

        The question is about the change as a whole, so the answer is not attached to a section. The
        answer and its diagrams go into the project's store first, and then this explanation takes
        them. The first diagram is the flow of the change and must follow the flow rules, or the model is
        asked once more. A link is kept only when it names a file of the list, at its first line.
        """
        stored = self._load(req, req.explanation_key or "")
        if stored is None:
            raise EngineError("explanation_missing",
                              "this explanation is no longer cached; press g to explain the file again")
        path, _text, doc = stored
        root = str(req.project_root)
        head = head_commit(root)
        store = changed_store.load(self._cache, root, head) if head else None
        if store is None or store.changed_files is None or head is None:
            raise EngineError("explanation_missing",
                              "the changed files are not listed yet; press D first")
        listed = frozenset(store.changed_files)

        found = _text_finder(root)

        def pick(structured: dict[str, Any]) -> list[Diagram]:
            linked = _listed_file_links(store, normalize_diagrams(structured, file_links=True))
            return [ready_for_flow(diagram) for diagram in linked]

        def check(structured: dict[str, Any], diagrams: list[Diagram]) -> tuple[str | None, str | None]:
            return _flow_problem_of(diagrams, listed, True), _label_problems(diagrams, found)

        ctx, call, flow, problem, gap = await self._ask_flow(
            req, emit, CHANGED_QUESTION_TASK, FOLLOW_UP_SCHEMA,
            {**_changed_question_values(store, req.question or ""), **self._sibling_values(req)}, pick, check)
        try:
            answer = normalize_answer(call.structured)
        except InvalidResponse as exc:
            raise EngineError("invalid_response", str(exc), retryable=True) from exc
        if problem:
            answer = f"{answer}\n\n{_no_flow_note(problem)}"
        elif gap:
            answer = f"{answer}\n\n{_gaps_note(gap)}"
        store_folder = changed_store.store_dir(self._cache, root, head)
        diagrams = self._write_diagrams(req, flow, store_folder)
        created_at = _timestamp()
        # Read again after the model ran, so an answer or a change to the list made meanwhile is kept.
        store = changed_store.load(self._cache, root, head)
        stored = self._load(req, req.explanation_key or "")
        if stored is None or store is None or store.changed_files is None:
            self._discard_diagrams(diagrams, store_folder)
            raise EngineError("explanation_missing",
                              "the changed files are no longer listed; press D first")
        path, _text, doc = stored
        store.changed_answers.extend(_changed_answers(req.question or "", answer, diagrams, created_at))
        try:
            changed_store.save(self._cache, root, head, store)
        except Exception:
            self._discard_diagrams(diagrams, store_folder)
            raise
        changed_store.pull(self._cache, store_folder, path, doc, store)
        text = render_document(doc)
        self._cache.put(path, text)
        # The diagrams as this explanation keeps them, under the names of its own copies.
        shown = [Diagram(name=entry.file[:-len(DIAGRAM_SUFFIX)], title=entry.title, mermaid="")
                 for entry in doc.changed_answers if entry.created_at == created_at and entry.file]
        entry = Question(question=req.question or "", answer=with_links(answer, shown),
                         created_at=created_at, line=None, fingerprint="")
        await emit(self._followup_message(req, ctx, entry, call, path, text, doc, shown))

    def _followup_message(self, req: ExplainRequest, ctx: ContextPackage, entry: Question,
                          call: _CallResult, path: Path, text: str, doc: Document,
                          diagrams: list[Diagram]) -> dict[str, Any]:
        return {
            "type": "result",
            "id": req.id,
            "view": req.view,
            "task": req.task,
            "line": req.line,
            "file": req.file_relpath,
            "snapshot_hash": ctx.snapshot_hash,
            "explain_language": req.explain_language,
            "target": {"start_line": req.target.start_line, "end_line": req.target.end_line},
            "explanation_key": req.explanation_key,
            "cache_path": str(path),
            "question": entry.question,
            "answer": entry.answer,
            "created_at": entry.created_at,
            "diagrams": [{"file": diagram.file_name, "title": diagram.title} for diagram in diagrams],
            "document": text,
            "sections": _section_dicts(doc),
            "session_id": call.session_id,
            "session_resumed": call.resumed,
            "cost_usd": call.cost_usd,
            "duration_ms": call.duration_ms,
        }

    async def _call_with_progress(
        self,
        req: ExplainRequest,
        ctx: ContextPackage | None,
        system_prompt: str,
        user_prompt: str,
        model: str | None,
        claude_path: str | None,
        emit: Emit,
        started: float,
        schema: dict = EXPLANATION_SCHEMA,
        *,
        fresh: bool = False,
    ) -> _CallResult:
        """Run the model while a ticker emits progress; cancels the ticker on exit."""
        chars = {"value": 0}
        # The model API reports the steps it has taken (model turns, tool calls); the CLI does not.
        steps: dict[str, dict[str, int] | None] = {"value": None}

        def on_progress(state: Any) -> None:
            chars["value"] = state.output_chars
            steps["value"] = getattr(state, "steps", None)

        async def ticker() -> None:
            while True:
                await asyncio.sleep(PROGRESS_INTERVAL_S)
                await _safe_emit(emit, protocol.progress(req.id, "running", _elapsed(started), chars["value"],
                                                         steps=steps["value"]))

        ticking = asyncio.create_task(ticker())
        try:
            return await self._call_model(req, system_prompt, user_prompt, model, claude_path, on_progress,
                                          schema=schema, fresh=fresh)
        finally:
            ticking.cancel()

    def _model_for(self, req: ExplainRequest) -> str | None:
        """Return the model a request uses: its own, the engine's, DOOM_CODE_READER_MODEL, or None (the CLI default)."""
        return req.model or self._config.claude_model or os.environ.get(api_route.MODEL_VAR) or None

    def _claude_path(self, model: str | None) -> str | None:
        """Return the Claude CLI's path, or None when MODEL is answered by a model API, which needs no CLI."""
        if api_route.is_api_model(model):
            return None
        path = locate_claude(self._config.claude_bin)
        if path is None:
            raise EngineError("claude_not_found", "the Claude Code CLI could not be found; to answer without it, "
                                                  "use a model name with a provider, such as anthropic/claude-opus-4-6",
                              retryable=False)
        return path

    async def _call_model(self, req: ExplainRequest, system_prompt: str, user_prompt: str, model: str | None,
                          claude_path: str | None, on_progress: Callable[[Any], None],
                          schema: dict = EXPLANATION_SCHEMA, *, fresh: bool = False) -> _CallResult:
        """Answer one call with a model API when MODEL names a provider, else with the Claude CLI."""
        if claude_path is None:
            return await self._call_api(req, system_prompt, user_prompt, model, on_progress, schema)
        return await self._call_claude(req, system_prompt, user_prompt, model, claude_path, on_progress,
                                       schema=schema, fresh=fresh)

    async def _call_api(self, req: ExplainRequest, system_prompt: str, user_prompt: str, model: str | None,
                        on_progress: Callable[[Any], None], schema: dict) -> _CallResult:
        """Answer with a model API (engine/api). It reads the same folders, with the same read-only tools, as the CLI."""
        try:
            route = api_route.resolve(model or "", os.environ)
        except ApiError as exc:
            raise EngineError(exc.code, exc.message, retryable=exc.retryable) from exc
        # Imported here, so that the Claude CLI path does not load the API backend.
        from engine.api.call import run_task
        folders = _reading_folders(req.project_root)
        started = time.monotonic()
        try:
            result = await run_task(
                route=route,
                system=_with_extra_dirs(system_prompt, folders),
                user=self._with_saved_explanation(req, user_prompt),
                schema=schema,
                sandbox=Sandbox(req.project_root, folders),
                timeout=max(req.timeout, API_MIN_TIMEOUT_S),
                progress=lambda info: on_progress(SimpleNamespace(
                    output_chars=info["chars"],
                    steps={"turns": info["turns"], "tool_calls": info["tool_calls"]})),
                effort=self._config.claude_effort,
            )
        except ApiError as exc:
            raise EngineError(exc.code, exc.message, retryable=exc.retryable, details=exc.details or None) from exc
        log.info("request %s: %s answered in %d turns with %d tool calls and %d tokens",
                 req.id, route.model_id, result.turns, result.tool_calls, result.usage.total)
        return _CallResult(structured=result.structured, session_id=None, resumed=False, cost_usd=None,
                           duration_ms=int((time.monotonic() - started) * 1000))

    def _with_saved_explanation(self, req: ExplainRequest, user_prompt: str) -> str:
        """Put the explanation a question is about into its prompt. The CLI keeps it in the session; the API has none."""
        if req.task not in (FOLLOW_UP_TASK, FOLLOW_UP_LINE_TASK, MODIFY_DIAGRAM_TASK,
                            DIAGRAM_QUESTION_TASK) or not req.explanation_key:
            return user_prompt
        stored = self._load(req, req.explanation_key)
        if stored is None:
            return user_prompt
        text = stored[1]
        if len(text) > MAX_EXPLANATION_CHARS:
            text = text[:MAX_EXPLANATION_CHARS] + "\n[the rest of the explanation is not shown]"
        return ("The explanation the reader is looking at follows, with the questions asked about it so far. "
                "Use it, and do not repeat it.\n\n<explanation>\n" + text + "\n</explanation>\n\n" + user_prompt)

    async def _call_claude(
        self,
        req: ExplainRequest,
        system_prompt: str,
        user_prompt: str,
        model: str | None,
        claude_path: str,
        on_progress: Callable[[Any], None],
        schema: dict = EXPLANATION_SCHEMA,
        *,
        fresh: bool = False,
    ) -> _CallResult:
        """Call the CLI, recovering from stale or in-use sessions (at most a few retries).

        A ``fresh`` call starts a new Claude session of its own. It is not recorded as the
        project's session, so the session that answers questions is left as it is.
        """
        root = str(req.project_root)
        schema_text = dump_schema(schema)
        folders = _reading_folders(req.project_root)
        system_prompt = _with_extra_dirs(system_prompt, folders)
        extra_dirs = tuple(str(folder) for folder in folders)
        for attempt in range(1, _MAX_ATTEMPTS + 1):
            if fresh:
                ref = SessionRef(session_id=str(uuid.uuid4()), resume=False)
            else:
                ref = self._sessions.ensure(root, req.explain_language)
            argv = build_argv(
                claude_path,
                json_schema=schema_text,
                system_prompt=system_prompt,
                session_id=ref.session_id,
                resume=ref.resume,
                max_budget_usd=self._config.max_budget_usd,
                model=model,
                effort=self._config.claude_effort,
                extra_dirs=extra_dirs,
            )
            log.info("request %s: claude call attempt %d (resume=%s)", req.id, attempt, ref.resume)
            outcome = await run_claude(
                argv,
                cwd=req.project_root,
                env=self._env,
                prompt=user_prompt,
                timeout=req.timeout,
                on_progress=on_progress,
            )
            stderr = outcome.stderr_tail
            if outcome.status == "not_found":
                raise EngineError("claude_not_found", "the Claude Code CLI could not be started", retryable=False)
            if outcome.status == "timeout":
                raise EngineError("claude_timeout", f"Claude did not finish within {req.timeout:.0f}s", retryable=True)

            result = outcome.state.result
            if result is None:
                if not fresh and "already in use" in stderr and not ref.resume:
                    # The session exists from an earlier, interrupted call. Continue it.
                    self._sessions.mark_started(root, ref.session_id, req.explain_language)
                    continue
                if not fresh and ref.resume and "No conversation found" in stderr:
                    self._sessions.reset(root)
                    continue
                raise EngineError(
                    "claude_failed",
                    "Claude exited without a result",
                    retryable=True,
                    details={"returncode": outcome.returncode, "stderr_tail": stderr[-500:]},
                )

            result_text = result.get("result") if isinstance(result.get("result"), str) else None
            if result.get("is_error"):
                if not fresh and ref.resume and ("No conversation found" in (result_text or "")
                                                 or "No conversation found" in stderr):
                    self._sessions.reset(root)
                    continue
                raise EngineError(
                    "claude_failed",
                    result_text or f"Claude reported an error ({result.get('subtype', 'unknown')})",
                    retryable=True,
                    details={"subtype": result.get("subtype"), "api_error_status": result.get("api_error_status")},
                )

            try:
                structured = parse_structured(result.get("structured_output"), result_text)
            except InvalidResponse as exc:
                raise EngineError("invalid_response", str(exc), retryable=True) from exc

            session_id = result.get("session_id") if isinstance(result.get("session_id"), str) else ref.session_id
            if not fresh:
                self._sessions.mark_started(root, session_id, req.explain_language)
            cost = result.get("total_cost_usd")
            duration = result.get("duration_ms")
            return _CallResult(
                structured=structured,
                session_id=session_id,
                resumed=ref.resume,
                cost_usd=float(cost) if isinstance(cost, (int, float)) else None,
                duration_ms=int(duration) if isinstance(duration, (int, float)) else 0,
            )
        raise EngineError("claude_failed", "Claude session could not be recovered", retryable=True)

    def _result_message(
        self,
        req: ExplainRequest,
        ctx: ContextPackage,
        key: str,
        cache_path: Path | None,
        text: str,
        doc: Document,
        *,
        cache_hit: bool,
        session_id: str | None,
        cost_usd: float | None,
        duration_ms: int,
        session_resumed: bool | None = None,
    ) -> dict[str, Any]:
        return {
            "type": "result",
            "id": req.id,
            "view": req.view,
            "task": req.task,
            "file": req.file_relpath,
            "snapshot_hash": ctx.snapshot_hash,
            "cache_hit": cache_hit,
            "explain_language": req.explain_language,
            "target": {"start_line": req.target.start_line, "end_line": req.target.end_line},
            "explanation_key": key,
            # None when the explanation has no file (it had no sections).
            "cache_path": str(cache_path) if cache_path is not None else None,
            "document": text,
            "summary": doc.summary,
            "sections": _section_dicts(doc),
            "dependencies": doc.dependencies,
            "data_flow": doc.data_flow,
            "notes": doc.notes,
            "warnings": doc.warnings,
            "session_id": session_id,
            "session_resumed": session_resumed,
            "cost_usd": cost_usd,
            "duration_ms": duration_ms,
        }


def _normalized_root(value: object) -> str:
    """Return the project root a client sent, as the engine names it (its real path), or raise bad_request."""
    if not isinstance(value, str) or not os.path.isabs(value):
        raise EngineError("bad_request", "'project_root' must be an absolute path")
    root = os.path.realpath(value)
    if not os.path.isdir(root):
        raise EngineError("bad_request", "'project_root' is not a directory")
    return root


def _archive_path(value: object, *, must_exist: bool) -> Path:
    """Return the zip file path a client sent. It must exist for an import; for an export its folder must."""
    if not isinstance(value, str) or not os.path.isabs(value):
        raise EngineError("bad_request", "'path' must be an absolute path")
    path = Path(value)
    if must_exist:
        if not path.is_file():
            raise EngineError("bad_request", "the file to import does not exist")
    elif path.is_dir() or not path.parent.is_dir():
        raise EngineError("bad_request", "the folder for the export does not exist, or the path is a folder")
    return path


def _set_changed_files(doc: Document, found: ChangedFiles | None) -> None:
    """Put the changed files that git found into DOC.

    When git could not compare the branch, the list is left out and a warning says why, so
    the reader is not left wondering where it went. Only one such warning is kept.
    """
    doc.warnings = [entry for entry in doc.warnings if entry.get("code") != CHANGED_FILES_WARNING]
    if found is None:
        doc.changed_files = None
        doc.changed_base = ""
        doc.warnings.append({
            "code": CHANGED_FILES_WARNING,
            "message": "the changed files are not listed: git could not compare this branch with the main branch",
            "section_id": None,
        })
        return
    doc.changed_files = found.files
    doc.changed_base = found.base


# Most files of the list that the prompt names. A branch with more still gets its question answered.
MAX_LISTED_FILES = 300


def _changed_question_values(doc: Document, question: str) -> dict[str, str]:
    """The prompt values that only a question about the changed files has."""
    files = doc.changed_files or []
    listed = [f"- {path}" for path in files[:MAX_LISTED_FILES]]
    if len(files) > MAX_LISTED_FILES:
        listed.append(f"- ... and {len(files) - MAX_LISTED_FILES} more")
    return {
        "base": doc.changed_base or "the main branch",
        "changed_files": "\n".join(listed) or "(git lists no changed files)",
        "question": question,
        "changed_flow": flow_rules(),
        "retry_note": "",
    }


def _retry_note(problems: str) -> str:
    """The prompt note that asks the model again, and says which rules its diagram broke."""
    return (f"Your last answer did not follow the rules for its diagram: {problems}. Answer again, and "
            "follow every rule for the diagram, including the rules for its links and its labels.")


def _text_finder(root: str) -> Callable[[str], bool | None]:
    """Return a check that a text is in the project at ROOT, which searches each text once."""
    seen: dict[str, bool | None] = {}

    def found(text: str) -> bool | None:
        if text not in seen:
            seen[text] = project_text.contains(root, text)
        return seen[text]

    return found


def _label_problems(diagrams: list[Diagram], found: Callable[[str], bool | None]) -> str | None:
    """Return what the first diagram lacks to show the screens in its arrow labels, or None when it has it all."""
    return ui_label_problem(diagrams[0], found) if diagrams else None


def _link_problems(structured: dict[str, Any], diagrams: list[Diagram]) -> str | None:
    """Return what the first diagram lacks in its links, or None when it has them all.

    A box that names a file must have a link, and each link the answer gave must have been kept.
    """
    if not diagrams:
        return None
    diagram = diagrams[0]
    gaps: list[str] = []
    unlinked = unlinked_file_labels(diagram)
    if unlinked:
        gaps.append("boxes that name a file have no link: " + ", ".join(unlinked))
    dropped = dropped_link_elements(structured, diagram)
    if dropped:
        gaps.append("these links did not match the project: " + ", ".join(dropped))
    return "; ".join(gaps) or None


def _gaps_note(gap: str) -> str:
    """The note on an answer whose diagram still lacks a link or a screen label after the retry."""
    return f"Some diagram details are missing: {gap}."


def _flow_problem_of(diagrams: list[Diagram], changed: frozenset[str], required: bool) -> str | None:
    """Return why the first of DIAGRAMS breaks a flow rule, or None when it does not.

    Nothing is checked when the list of changed files is empty, since a flow cannot link a file then.
    A missing diagram is a fault only when REQUIRED.
    """
    if not changed:
        return None
    if not diagrams:
        return "the answer had no flow diagram" if required else None
    return flow_problem(diagrams[0], changed)


def _no_flow_note(problem: str) -> str:
    return f"No flow diagram was kept: {problem}."


def _unchanged_diagram_note(problem: str) -> str:
    return f"The diagram is unchanged: {problem}."


def _listed_file_links(doc: Document, diagrams: list[Diagram]) -> list[Diagram]:
    """Keep only the links to the files that the branch changed, each at its first line.

    A link may name a changed file by its path, or by its file name alone when only one
    changed file has that name. Any other link is dropped, and so is its number on the diagram.
    """
    listed = list(doc.changed_files or [])
    by_name: dict[str, list[str]] = {}
    for path in listed:
        by_name.setdefault(path.rsplit("/", 1)[-1], []).append(path)
    checked: list[Diagram] = []
    for diagram in diagrams:
        kept: list[Link] = []
        for link in diagram.links:
            if link.file in listed:
                path: str | None = link.file
            else:
                matches = by_name.get(link.file, [])
                path = matches[0] if len(matches) == 1 else None
            if path is not None:
                kept.append(replace(link, file=path, line=1, symbol=""))
        checked.append(complete_links(replace(diagram, links=tuple(kept))))
    return checked


def _changed_answers(question: str, answer: str, diagrams: list[Diagram],
                     created_at: str) -> list[ChangedAnswer]:
    """Return the entries for one answer: one per diagram, with the answer's text under the first.

    An answer without a diagram is one entry, headed by the question.
    """
    if not diagrams:
        return [ChangedAnswer(title=question, question=question, answer=answer, created_at=created_at)]
    entries: list[ChangedAnswer] = []
    for index, diagram in enumerate(diagrams):
        text = with_links(answer, [diagram]) if index == 0 else link_line(diagram)
        entries.append(ChangedAnswer(title=diagram.title, question=question, answer=text,
                                     file=diagram.file_name, created_at=created_at))
    return entries


def _questions_text(entries: list[Question]) -> str:
    """The questions and their answers, numbered in the order asked, without their diagram links."""
    blocks = []
    for number, entry in enumerate(entries, start=1):
        body, _links = split_links(entry.answer)
        blocks.append(f"Question {number}: {entry.question}\nAnswer {number}:\n{body}")
    return "\n\n".join(blocks)


def _summary_context(section: Section, line: int | None) -> str:
    """The explanation that the questions were asked about: the section's, and the line's detail when they are about a line."""
    parts = [section.explanation]
    if line is not None:
        detail = next((item for item in section.detail if item.line == line), None)
        if detail is not None:
            parts.append(f"Line {line}: {detail.explanation}")
    return "\n\n".join(part for part in parts if part)


def _drop_entry(entries: list[Question], created_at: str | None) -> bool:
    """Remove the question CREATED at CREATED_AT from ENTRIES, in place. Return whether it was there."""
    for index, entry in enumerate(entries):
        if entry.created_at == created_at:
            del entries[index]
            return True
    return False


def _section_linking(doc: Document, file_name: str) -> Section | None:
    """Return the section whose question or answer links to the diagram FILE_NAME, or None."""
    for section in doc.sections:
        for entry in [*section.followups, *section.line_followups]:
            if file_name in linked_files(entry.answer):
                return section
    return None


def _diagram_owner(doc: Document, file_name: str) -> tuple[Section | None, ChangedAnswer | None] | None:
    """Return where the diagram FILE_NAME is shown: (section, None) when a section question links to
    it, or (None, answer) for the answer under the Changed files list whose diagram it is. None when
    no part of the explanation shows it."""
    for section in doc.sections:
        for question in section.followups:
            if file_name in linked_files(question.answer):
                return section, None
    for answer in doc.changed_answers:
        if answer.file == file_name:
            return None, answer
    return None


def _modify_values(req: ExplainRequest, old_text: str, *, flow: bool = False) -> dict[str, str]:
    """Return the prompt values of a diagram change: the diagram as it is, its links, the request.

    The jump lines are read back as the links they are, so that the model keeps the links of
    code that did not change. The diagram source is given without them. With FLOW, the diagram is
    the flow of a change, and the flow rules are given too.
    """
    source, links = read_jump_links(old_text)
    link_lines = [f"  [{link.number}] {link.element} -> {link.file} line {link.line}" for link in links]
    return {
        "question": req.question or "",
        "diagram_source": source,
        "diagram_links": "\n".join(link_lines) or "  (none)",
        "changed_flow": flow_rules() if flow else "",
        "retry_note": "",
    }


def _prompt_values(req: ExplainRequest, ctx: ContextPackage) -> dict[str, str]:
    symbol_note = f", symbol: {req.symbol}" if req.symbol else ""
    truncated_note = (
        " The snapshot was trimmed; say so in notes if it limits your explanation."
        if ctx.truncated
        else ""
    )
    return {
        "task_title": req.task.replace("_", " "),
        "file": ctx.file_relpath,
        "language": ctx.language,
        "project_root": str(req.project_root),
        "target_start": str(req.target.start_line),
        "target_end": str(req.target.end_line),
        "point_line": str(req.point_line or req.target.start_line),
        "symbol": req.symbol or "(unknown)",
        "symbol_note": symbol_note,
        "window_start": str(ctx.window_start),
        "window_end": str(ctx.window_end),
        "total_lines": str(ctx.total_lines),
        "truncated_note": truncated_note,
        "question": req.question or "",
        "snippet": ctx.numbered_snippet,
    }


WHOLE_FILE_SCOPE = "whole-file"
_WHOLE_FILE_PREFIX = f"{WHOLE_FILE_SCOPE}-"


def _replace_stored_diagram(cache: ExplanationCache, folder: Path, name: str, text: str) -> None:
    """Make the diagram NAME of the Changed files store's FOLDER have TEXT, keeping the old text beside it."""
    old = cache.read_diagram_in(folder, name)
    if old is not None:
        cache.put(folder / f"{name[:-len(DIAGRAM_SUFFIX)]}.previous.mmd", old)
    cache.put(folder / name, text)


def _scope(req: ExplainRequest) -> str:
    """Return the scope part of an explanation's file name: the whole file, or its lines."""
    if req.task == WHOLE_FILE_TASK:
        return WHOLE_FILE_SCOPE
    return f"lines-{req.target.start_line}-{req.target.end_line}"


def _section_dicts(doc: Document) -> list[dict[str, Any]]:
    """Describe each section for the client: its lines, text and questions."""
    return [
        {
            "id": section.id,
            "source_start": section.source_start,
            "source_end": section.source_end,
            "title": section.title,
            "explanation": section.explanation,
            "followups": [
                {"question": entry.question, "answer": entry.answer, "created_at": entry.created_at,
                 "line": entry.line}
                for entry in [*section.followups, *section.line_followups]
            ],
            "refreshed_at": section.refreshed_at,
            "detail": [
                {"line": entry.line, "explanation": entry.explanation}
                for entry in section.detail
            ],
        }
        for section in doc.sections
    ]


def _carry_questions(previous: Document, doc: Document, lines: list[str]) -> None:
    """Keep the questions of ``previous`` on the sections of ``doc`` that cover the same lines.

    A question about one line is kept only while that line is the same: it has the same
    number, and the same code as when the question was asked.
    """
    for section in doc.sections:
        old = previous.find_section(section.source_start, section.source_end)
        if old is None:
            continue
        section.followups = list(old.followups)
        section.line_followups = [
            entry for entry in old.line_followups
            if entry.line is not None and entry.fingerprint
            and section.source_start <= entry.line <= section.source_end
            and detail_fingerprint(lines, entry.line, entry.line) == entry.fingerprint
        ]


def _line_question_values(req: ExplainRequest, section: Section, lines: list[str]) -> dict[str, str]:
    """Check that the line of a question can be asked about, and return its prompt values.

    The line must belong to the section and must hold code. Its detail explanation, if it has one,
    is given to the model, so that the answer adds to it.
    """
    number = req.line
    if number is None or not section.source_start <= number <= section.source_end or number > len(lines) \
            or not code_text(lines[number - 1]).strip():
        raise EngineError("bad_request", "that line has no code to ask about in this section", retryable=False)
    explained = next((item.explanation for item in section.detail if item.line == number), None)
    return {
        "line": str(number),
        "line_code": code_text(lines[number - 1]),
        "line_explanation": explained or "(no detail explanation for this line yet)",
    }


def _carry_details(previous: Document, doc: Document, lines: list[str]) -> None:
    """Keep the detail explanation of a section while the lines it was made from are unchanged.

    The detail is kept with the fingerprint of those lines. When a line of the section was
    edited, moved, or gained or lost its code, the fingerprint differs, so the whole detail
    is dropped and the reader asks for it again. A detail saved without a fingerprint is
    dropped too, because nothing shows that it still fits the file.
    """
    for section in doc.sections:
        old = previous.find_section(section.source_start, section.source_end)
        if old is None or not old.detail or not old.detail_fingerprint:
            continue
        if old.detail_fingerprint == detail_fingerprint(lines, section.source_start, section.source_end):
            section.detail = list(old.detail)
            section.detail_fingerprint = old.detail_fingerprint


@dataclass(frozen=True)
class _Piece:
    """A few lines of one lines group, explained in one model call."""

    group_start: int
    group_end: int
    start: int
    end: int


def _detail_pieces(doc: Document, total: int) -> list[_Piece]:
    """Cut each lines group of ``doc`` into pieces of at most DETAIL_CHUNK_LINES lines, in file order.

    A group that runs past the end of the file (the file was shortened since it was
    explained) is detailed up to its last line. A group that starts past it is skipped.
    """
    pieces: list[_Piece] = []
    for section in doc.sections:
        end = min(section.source_end, total)
        if section.source_start > end:
            continue
        for start, stop in _split_range(section.source_start, end, DETAIL_CHUNK_LINES):
            pieces.append(_Piece(group_start=section.source_start, group_end=section.source_end,
                                 start=start, end=stop))
    return pieces


def _split_range(start: int, end: int, size: int) -> list[tuple[int, int]]:
    """Split START..END into the fewest pieces of at most SIZE lines, of equal length where possible."""
    length = end - start + 1
    count = -(-length // size)  # ceiling division
    base, extra = divmod(length, count)
    ranges: list[tuple[int, int]] = []
    cursor = start
    for index in range(count):
        span = base + (1 if index < extra else 0)
        ranges.append((cursor, cursor + span - 1))
        cursor += span
    return ranges


def _reading_folders(project_root: Path) -> tuple[Path, ...]:
    """Return the folders outside the project that the reader may read.

    The first is the folder the project sits in, which makes the project's sibling projects readable, such as a
    front-end repo next to a back-end one. It is left out when that folder is the home folder or the root: a
    project kept directly in the home folder would otherwise make every file in the home folder readable.
    The folders listed in DOOM_CODE_READER_FOLDERS (separated like PATH) come after it, when they exist.
    """
    folders: list[Path] = []
    parent = siblings.sibling_folder(project_root)
    if parent is not None:
        folders.append(parent)
    for raw in os.environ.get(api_route.FOLDERS_VAR, "").split(os.pathsep):
        if raw.strip():
            folder = Path(raw.strip()).expanduser().resolve()
            if folder.is_dir() and folder not in folders:
                folders.append(folder)
    return tuple(folders)


def _with_extra_dirs(system_prompt: str, extra_dirs: tuple[Path, ...]) -> str:
    """Name the folders outside the project that the read-only tools can read, for the model."""
    if not extra_dirs:
        return system_prompt
    listed = "\n".join(f"- {folder}" for folder in extra_dirs)
    return (f"{system_prompt}\n\nBesides the project root, the read-only tools can read these folders. "
            "When the code you need is in one of them, read it there, and link a file in one of them by its "
            f"absolute path:\n{listed}")


def _timestamp() -> str:
    """Return the current UTC time, to the microsecond, so that later entries sort after earlier ones."""
    return datetime.now(timezone.utc).isoformat(timespec="microseconds")


def _elapsed(started: float) -> int:
    return int((time.monotonic() - started) * 1000)


async def _safe_emit(emit: Emit, message: dict[str, Any]) -> None:
    """Emit without letting a dead connection crash the request handler."""
    try:
        await emit(message)
    except (ConnectionError, OSError, RuntimeError):
        log.debug("client went away before message %s could be delivered", message.get("type"))
