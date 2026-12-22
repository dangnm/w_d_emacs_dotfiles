"""Pipeline tests: orchestrator, request registry, CLI runner, and the socket server.

They run the real code paths against ``tests/fixtures/fake_claude.py``, so no
network calls or API costs are involved.
"""

from __future__ import annotations

import asyncio
import json
import os
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

from engine import changed_store, protocol
from engine.cache import ExplanationCache, project_folder
from engine.prompts import build_user_prompt
from engine.versions import WORKING_KEEP, head_commit
from engine.claude.cli import build_env, run_claude
from engine.claude.session import SessionStore
from engine.diagrams import Link
from engine.orchestrator import EngineError, Orchestrator, _reading_folders
from engine.models.request import BadRequest, parse_explain
from engine.models.response import NO_DETAIL_TEXT
from engine.org import ChangedAnswer, Document, Section
from engine.org import parse as parse_document
from engine.org import render as render_document
from engine.requests import REASON_SUPERSEDED, RequestRegistry
from engine.server import EngineServer
from tests.helpers import (
    EnvPatch,
    FAKE_CLAUDE,
    Collector,
    explain_message,
    fake_env,
    make_config,
    make_project,
)

ENGINE_ROOT = Path(__file__).resolve().parent.parent


class PipelineCase(unittest.IsolatedAsyncioTestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        base = Path(self._tmp.name).resolve()
        self.project = base / "project"
        self.project.mkdir()
        self.source = make_project(self.project)
        self.state = base / "state"
        self.state.mkdir()
        self.state_file = base / "fake_sessions.json"
        self.argv_log = base / "argv.log"
        self.config = make_config(self.state)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def _orchestrator(self, config=None) -> tuple[Orchestrator, RequestRegistry]:
        registry = RequestRegistry()
        orchestrator = Orchestrator(
            config or self.config,
            SessionStore(self.state / "sessions.json"),
            ExplanationCache(self.state / "cache"),
            registry,
        )
        return orchestrator, registry

    def _calls(self) -> list[list[str]]:
        if not self.argv_log.exists():
            return []
        return [json.loads(line) for line in self.argv_log.read_text(encoding="utf-8").splitlines()]


class OrchestratorTests(PipelineCase):
    async def test_successful_explanation_is_validated_and_emitted(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            emit = Collector()
            await orchestrator.handle_explain(explain_message(self.project, self.source), emit, "o")
        results = emit.of_type("result")
        self.assertEqual(len(results), 1, emit.messages)
        result = results[0]
        self.assertFalse(result["cache_hit"])
        # explain_file covers the whole 7-line sample, whatever target the client sent.
        self.assertEqual(result["sections"][0]["source_start"], 1)
        self.assertEqual(result["sections"][0]["source_end"], 7)
        self.assertEqual(result["target"], {"start_line": 1, "end_line": 7})
        self.assertEqual(result["explain_language"], "Vietnamese")
        self.assertEqual(result["file"], "lisp/sample.el")
        self.assertIsNotNone(result["session_id"])
        self.assertEqual(emit.of_type("error"), [])

    async def test_explanation_is_stored_in_its_project_folder(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            emit = Collector()
            await orchestrator.handle_explain(explain_message(self.project, self.source), emit, "o")
        result = emit.of_type("result")[0]
        path = Path(result["cache_path"])
        self.assertTrue(path.exists())
        rel = path.relative_to(self.state / "cache")
        self.assertEqual(rel.parts[0], project_folder(str(self.project)))
        self.assertEqual(rel.parts[1:3], ("lisp", "sample.el"))
        text = path.read_text(encoding="utf-8")
        self.assertIn(f"#+KEY: {result['explanation_key']}", text)
        self.assertIn("#+MODEL: default", text)

    async def test_block_explanation_stays_within_its_target(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            emit = Collector()
            await orchestrator.handle_explain(explain_message(self.project, self.source, task="explain_block",
                                                              target=(2, 2)), emit, "o")
        result = emit.of_type("result")[0]
        self.assertEqual((result["sections"][0]["source_start"], result["sections"][0]["source_end"]), (2, 2))

    async def test_progress_phases_are_reported(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            emit = Collector()
            await orchestrator.handle_explain(explain_message(self.project, self.source), emit, "o")
        phases = [m["phase"] for m in emit.of_type("progress")]
        self.assertIn("building_context", phases)
        self.assertIn("validating", phases)

    async def test_second_identical_request_is_a_cache_hit(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            await orchestrator.handle_explain(explain_message(self.project, self.source, target=(1, 1)),
                                              Collector(), "o")
            calls_before = len(self._calls())
            emit = Collector()
            await orchestrator.handle_explain(explain_message(self.project, self.source, request_id="r-2",
                                                              target=(1, 1)), emit, "o")
        self.assertEqual(len(self._calls()), calls_before, "cache hit must not call claude")
        self.assertTrue(emit.of_type("result")[0]["cache_hit"])

    async def test_use_cache_false_forces_a_fresh_call(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            await orchestrator.handle_explain(explain_message(self.project, self.source), Collector(), "o")
            before = len(self._calls())
            await orchestrator.handle_explain(explain_message(self.project, self.source, request_id="r-2",
                                                              use_cache=False), Collector(), "o")
        self.assertEqual(len(self._calls()), before + 1)

    async def test_follow_up_requests_resume_the_project_session(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            first_emit, second_emit = Collector(), Collector()
            # Two different tasks, so the second call is not served from the cache.
            await orchestrator.handle_explain(explain_message(self.project, self.source, task="explain_block",
                                                              target=(1, 1)), first_emit, "o")
            await orchestrator.handle_explain(explain_message(self.project, self.source, request_id="r-2",
                                                              task="explain_function", target=(2, 2)),
                                              second_emit, "o")
        first, second = self._calls()
        self.assertIn("--session-id", first)
        self.assertIn("--resume", second)
        self.assertEqual(first[first.index("--session-id") + 1], second[second.index("--resume") + 1])
        self.assertIs(first_emit.of_type("result")[0]["session_resumed"], False)
        self.assertIs(second_emit.of_type("result")[0]["session_resumed"], True)

    async def test_stale_session_is_recreated(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            sessions = orchestrator._sessions
            ref = sessions.ensure(str(self.project))
            sessions.mark_started(str(self.project), ref.session_id)  # store says started, CLI does not know it
            emit = Collector()
            await orchestrator.handle_explain(explain_message(self.project, self.source), emit, "o")
        self.assertEqual(len(emit.of_type("result")), 1, emit.messages)
        self.assertEqual(emit.of_type("error"), [])

    async def test_session_in_use_is_resumed_instead_of_failing(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            sessions = orchestrator._sessions
            ref = sessions.ensure(str(self.project))  # store says new
            self.state_file.write_text(json.dumps([ref.session_id]), encoding="utf-8")  # CLI already has it
            emit = Collector()
            await orchestrator.handle_explain(explain_message(self.project, self.source), emit, "o")
        self.assertEqual(len(emit.of_type("result")), 1, emit.messages)
        self.assertEqual(emit.of_type("error"), [])

    async def test_bad_json_from_model_is_invalid_response(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="not_json")):
            orchestrator, _ = self._orchestrator()
            emit = Collector()
            await orchestrator.handle_explain(explain_message(self.project, self.source), emit, "o")
        error = emit.of_type("error")[0]
        self.assertEqual(error["code"], "invalid_response")
        self.assertTrue(error["retryable"])

    async def test_api_error_is_claude_failed_with_message(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="is_error")):
            orchestrator, _ = self._orchestrator()
            emit = Collector()
            await orchestrator.handle_explain(explain_message(self.project, self.source), emit, "o")
        error = emit.of_type("error")[0]
        self.assertEqual(error["code"], "claude_failed")
        self.assertIn("Credit balance", error["message"])
        self.assertEqual(emit.of_type("result"), [])

    async def test_missing_result_reports_stderr_tail(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="no_result")):
            orchestrator, _ = self._orchestrator()
            emit = Collector()
            await orchestrator.handle_explain(explain_message(self.project, self.source), emit, "o")
        error = emit.of_type("error")[0]
        self.assertEqual(error["code"], "claude_failed")
        self.assertIn("boom", error["details"]["stderr_tail"])

    async def test_out_of_range_sections_are_dropped_and_reported(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="bad_range")):
            orchestrator, _ = self._orchestrator()
            emit = Collector()
            await orchestrator.handle_explain(explain_message(self.project, self.source, target=(1, 2)), emit, "o")
        result = emit.of_type("result")[0]
        self.assertEqual(len(result["sections"]), 1)
        self.assertIn("range_out_of_bounds", [w["code"] for w in result["warnings"]])

    async def test_missing_claude_binary_is_reported(self) -> None:
        config = make_config(self.state, claude_bin="/definitely/not/here/claude")
        orchestrator, _ = self._orchestrator(config)
        emit = Collector()
        await orchestrator.handle_explain(explain_message(self.project, self.source), emit, "o")
        self.assertEqual(emit.of_type("error")[0]["code"], "claude_not_found")

    async def test_bad_request_is_reported_without_registering(self) -> None:
        orchestrator, registry = self._orchestrator()
        emit = Collector()
        await orchestrator.handle_explain(explain_message(self.project, self.source, task="ask"), emit, "o")
        self.assertEqual(emit.of_type("error")[0]["code"], "bad_request")
        self.assertEqual(len(registry), 0)

    async def test_duplicate_request_id_is_rejected(self) -> None:
        orchestrator, registry = self._orchestrator()
        first = orchestrator.accept_explain(explain_message(self.project, self.source), "o")
        self.assertNotIsInstance(first, dict)
        second = orchestrator.accept_explain(explain_message(self.project, self.source), "o")
        self.assertEqual(second["code"], "bad_request")
        registry.finish(first.id)

    async def test_secrets_in_environment_are_dropped_for_the_cli(self) -> None:
        env = build_env({"ANTHROPIC_API_KEY": "secret", "HOME": "/h"}, ("ANTHROPIC_API_KEY",))
        self.assertNotIn("secret", json.dumps(env))


class CancellationAndSupersedeTests(PipelineCase):
    async def test_cancel_while_running_kills_claude_and_reports_client_reason(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="sleep", sleep=30)):
            orchestrator, registry = self._orchestrator()
            emit = Collector()
            task = asyncio.create_task(orchestrator.handle_explain(explain_message(self.project, self.source),
                                                                   emit, "o"))
            await self._wait_for(lambda: any(m.get("type") == "progress" and m.get("phase") == "running"
                                             for m in emit.messages))
            started = time.monotonic()
            self.assertTrue(registry.cancel("r-1", "client"))
            # The handler re-raises CancelledError after reporting it, so the task ends cancelled.
            with self.assertRaises(asyncio.CancelledError):
                await asyncio.wait_for(task, timeout=10)
        self.assertLess(time.monotonic() - started, 8, "child process should be terminated promptly")
        cancelled = emit.of_type("cancelled")
        self.assertEqual(cancelled[0]["reason"], "client")
        self.assertEqual(len(registry), 0)

    async def test_newer_request_for_same_view_supersedes_the_older(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="sleep", sleep=30)):
            orchestrator, registry = self._orchestrator()
            old_emit, new_emit = Collector(), Collector()
            old_task = asyncio.create_task(orchestrator.handle_explain(
                explain_message(self.project, self.source, request_id="old", use_cache=False), old_emit, "o"))
            await self._wait_for(lambda: any(m.get("phase") == "running" for m in old_emit.messages))
            new_task = asyncio.create_task(orchestrator.handle_explain(
                explain_message(self.project, self.source, request_id="new", use_cache=False), new_emit, "o"))
            with self.assertRaises(asyncio.CancelledError):
                await asyncio.wait_for(old_task, timeout=10)
            self.assertEqual(old_emit.of_type("cancelled")[0]["reason"], REASON_SUPERSEDED)
            new_task.cancel()
            try:
                await new_task
            except asyncio.CancelledError:
                pass
        self.assertEqual(len(registry), 0)

    async def test_cancel_before_start_is_honoured(self) -> None:
        orchestrator, registry = self._orchestrator()
        accepted = orchestrator.accept_explain(explain_message(self.project, self.source), "o")
        registry.cancel(accepted.id, "client")
        emit = Collector()
        await orchestrator.run_explain(accepted, emit)
        self.assertEqual(emit.of_type("cancelled")[0]["reason"], "client")
        self.assertEqual(len(registry), 0)

    async def test_run_claude_timeout_terminates_the_child(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="sleep", sleep=30)):
            env = build_env(dict(os.environ), ())
        outcome = await run_claude(
            [str(FAKE_CLAUDE), "--session-id", "00000000-0000-4000-8000-0000000000aa"],
            cwd=self.project,
            env=env,
            prompt="x",
            timeout=1.0,
        )
        self.assertEqual(outcome.status, "timeout")

    async def _wait_for(self, predicate, timeout: float = 10.0) -> None:
        deadline = time.monotonic() + timeout
        while not predicate():
            if time.monotonic() > deadline:
                self.fail("condition not reached in time")
            await asyncio.sleep(0.02)


class ServerTests(PipelineCase):
    """Protocol-level tests against a real UNIX socket served in this process."""

    async def asyncSetUp(self) -> None:
        self.socket_path = Path(tempfile.mkdtemp(prefix="dcr-")) / "s.sock"
        self.config = make_config(self.state, socket_path=self.socket_path)
        registry = RequestRegistry()
        orchestrator = Orchestrator(self.config, SessionStore(self.state / "sessions.json"),
                                    ExplanationCache(self.state / "cache"), registry)
        from engine.claude.cli import probe_claude

        self.server = EngineServer(self.config, orchestrator, registry, probe_claude(str(FAKE_CLAUDE)))
        await self.server.start()
        self.serve_task = asyncio.create_task(self.server.serve())

    async def asyncTearDown(self) -> None:
        if not self.serve_task.done():
            self.server.request_stop("test teardown")
            await asyncio.wait_for(self.serve_task, timeout=10)

    async def _connect(self):
        return await asyncio.open_unix_connection(str(self.socket_path))

    @staticmethod
    async def _read_until(reader, predicate, timeout: float = 20.0) -> list[dict]:
        seen: list[dict] = []
        deadline = time.monotonic() + timeout
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise AssertionError(f"timed out; saw {seen}")
            line = await asyncio.wait_for(reader.readline(), timeout=remaining)
            if not line:
                raise AssertionError(f"connection closed; saw {seen}")
            message = json.loads(line)
            seen.append(message)
            if predicate(message):
                return seen

    async def test_ping_reports_claude_flags(self) -> None:
        reader, writer = await self._connect()
        writer.write(protocol.encode({"type": "ping"}))
        await writer.drain()
        pong = (await self._read_until(reader, lambda m: m["type"] == "pong"))[-1]
        self.assertEqual(pong["protocol"], 1)
        self.assertTrue(pong["claude"]["flags_ok"])
        writer.close()

    async def test_explain_round_trip_over_socket(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            reader, writer = await self._connect()
            writer.write(protocol.encode(explain_message(self.project, self.source)))
            await writer.drain()
            messages = await self._read_until(reader, lambda m: m["type"] in ("result", "error"))
        result = messages[-1]
        self.assertEqual(result["type"], "result", messages)
        self.assertEqual(result["id"], "r-1")
        self.assertEqual(result["sections"][0]["source_start"], 1)
        self.assertEqual(result["sections"][0]["source_end"], 7)
        writer.close()

    async def test_malformed_and_unknown_messages_get_errors(self) -> None:
        reader, writer = await self._connect()
        writer.write(b"this is not json\n")
        writer.write(protocol.encode({"type": "frobnicate", "id": "x"}))
        await writer.drain()
        first = await asyncio.wait_for(reader.readline(), 10)
        second = await asyncio.wait_for(reader.readline(), 10)
        self.assertEqual(json.loads(first)["code"], "bad_request")
        self.assertEqual(json.loads(second)["code"], "bad_request")
        writer.close()

    async def test_status_cache_and_session_messages(self) -> None:
        reader, writer = await self._connect()
        writer.write(protocol.encode({"type": "status"}))
        writer.write(protocol.encode({"type": "clear_cache"}))
        writer.write(protocol.encode({"type": "reset_session", "project_root": str(self.project)}))
        await writer.drain()
        seen = await self._read_until(reader, lambda m: m["type"] == "session_reset")
        types = {m["type"] for m in seen}
        self.assertTrue({"status", "cache_cleared", "session_reset"} <= types)
        writer.close()

    async def test_shutdown_message_stops_the_server(self) -> None:
        reader, writer = await self._connect()
        writer.write(protocol.encode({"type": "shutdown"}))
        await writer.drain()
        await self._read_until(reader, lambda m: m["type"] == "bye")
        # The client is still connected here: shutdown must not wait for it to hang up.
        await asyncio.wait_for(self.serve_task, timeout=10)
        self.assertFalse(self.socket_path.exists())
        writer.close()


class CacheUntilRefreshTests(PipelineCase):
    async def test_an_edited_source_is_a_new_version_carried_from_the_old_one(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            first = Collector()
            await orchestrator.handle_explain(explain_message(self.project, self.source, request_id="c-1"),
                                              first, "o")
            self.assertFalse(first.of_type("result")[0]["cache_hit"])
            first_blob = parse_document(first.of_type("result")[0]["document"]).blob

            # The file was edited: it is another version. Only the new line is explained again, and the rest of
            # the explanation is carried over.
            edited = self.source.read_text(encoding="utf-8") + "\n;; a new comment line\n"
            again = Collector()
            await orchestrator.handle_explain(
                explain_message(self.project, self.source, request_id="c-2", content=edited), again, "o")
            self.assertFalse(again.of_type("result")[0]["cache_hit"], again.messages)
            new_doc = parse_document(again.of_type("result")[0]["document"])
            self.assertEqual(new_doc.carried_from, first_blob)
            self.assertNotEqual(new_doc.blob, first_blob)
            self.assertEqual(len(self._calls()), 2, "one call for the new line, none for the rest")

            # The original text still has its own explanation, which is served from the cache.
            original = Collector()
            await orchestrator.handle_explain(explain_message(self.project, self.source, request_id="c-3"),
                                              original, "o")
            self.assertTrue(original.of_type("result")[0]["cache_hit"], original.messages)
            self.assertEqual(len(self._calls()), 2)

            # Refreshing (use_cache false) explains the edited text in full, and replaces its entry.
            refreshed = Collector()
            await orchestrator.handle_explain(
                explain_message(self.project, self.source, request_id="c-4", content=edited, use_cache=False),
                refreshed, "o")
            self.assertFalse(refreshed.of_type("result")[0]["cache_hit"])
            self.assertEqual(len(self._calls()), 3)

    async def test_refresh_changes_one_section_until_the_explanation_is_regenerated(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            first = Collector()
            await orchestrator.handle_explain(explain_message(self.project, self.source, request_id="s-1"),
                                              first, "o")
            explained = first.of_type("result")[0]
            section = explained["sections"][0]
            lines = (section["source_start"], section["source_end"])

            refresh = Collector()
            await orchestrator.handle_explain(
                explain_message(self.project, self.source, task="explain_section", target=lines,
                                view="view-refresh-1", request_id="s-2", use_cache=False,
                                explanation_key=explained["explanation_key"]),
                refresh, "o")
            self.assertEqual(refresh.of_type("error"), [], refresh.messages)
            answer = refresh.of_type("result")[0]
            self.assertEqual(answer["task"], "explain_section")
            self.assertEqual(answer["target"], {"start_line": lines[0], "end_line": lines[1]})
            self.assertIn("làm mới", answer["explanation"])
            self.assertIn("làm mới", answer["document"])
            self.assertEqual(answer["sections"][0]["explanation"], answer["explanation"])

            # The next explanation of the file shows the refreshed section, from the cache.
            cached = Collector()
            await orchestrator.handle_explain(explain_message(self.project, self.source, request_id="s-3"),
                                              cached, "o")
            result = cached.of_type("result")[0]
            self.assertTrue(result["cache_hit"])
            self.assertIn("làm mới", result["sections"][0]["explanation"])
            self.assertEqual(result["document"], answer["document"])

            # A full refresh (use_cache false) supersedes the section refresh.
            full = Collector()
            await orchestrator.handle_explain(
                explain_message(self.project, self.source, request_id="s-4", use_cache=False), full, "o")
            self.assertNotIn("làm mới", full.of_type("result")[0]["sections"][0]["explanation"])

    async def test_refresh_resets_the_questions_asked_before_it(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            first = Collector()
            await orchestrator.handle_explain(explain_message(self.project, self.source, request_id="r-1"),
                                              first, "o")
            explained = first.of_type("result")[0]
            key = explained["explanation_key"]
            lines = (explained["sections"][0]["source_start"], explained["sections"][0]["source_end"])

            asked = explain_message(self.project, self.source, task="follow_up", target=lines,
                                    question="Old question?", view="view-old-1", request_id="r-2",
                                    explanation_key=key)
            await orchestrator.handle_explain(asked, Collector(), "o")

            refresh = Collector()
            await orchestrator.handle_explain(
                explain_message(self.project, self.source, task="explain_section", target=lines,
                                view="view-refresh-2", request_id="r-3", use_cache=False,
                                explanation_key=key),
                refresh, "o")
            self.assertEqual(refresh.of_type("error"), [], refresh.messages)
            self.assertEqual(refresh.of_type("result")[0]["sections"][0]["followups"], [])
            self.assertNotIn("Old question?", refresh.of_type("result")[0]["document"])

            after = Collector()
            await orchestrator.handle_explain(explain_message(self.project, self.source, request_id="r-4"),
                                              after, "o")
            self.assertEqual(after.of_type("result")[0]["sections"][0]["followups"], [])

            # A question asked after the refresh is shown again.
            asked_again = explain_message(self.project, self.source, task="follow_up", target=lines,
                                          question="New question?", view="view-new-1", request_id="r-5",
                                          explanation_key=key)
            await orchestrator.handle_explain(asked_again, Collector(), "o")
            later = Collector()
            await orchestrator.handle_explain(explain_message(self.project, self.source, request_id="r-6"),
                                              later, "o")
            self.assertEqual([entry["question"] for entry in later.of_type("result")[0]["sections"][0]["followups"]],
                             ["New question?"])

    async def test_section_refresh_needs_the_explanation_on_disk(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            emit = Collector()
            await orchestrator.handle_explain(
                explain_message(self.project, self.source, task="explain_section", target=(1, 7),
                                view="view-refresh-3", request_id="s-9", use_cache=False,
                                explanation_key="b" * 64),
                emit, "o")
        self.assertEqual(emit.of_type("error")[0]["code"], "explanation_missing")
        self.assertEqual(self._calls(), [], "no model call when there is nothing to change")


class FollowUpPipelineTests(PipelineCase):
    async def _explain_file(self, orchestrator: Orchestrator) -> dict:
        emit = Collector()
        await orchestrator.handle_explain(explain_message(self.project, self.source, request_id="e-0"), emit, "o")
        return emit.of_type("result")[0]

    async def test_answer_is_nested_under_its_section_and_kept(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain_file(orchestrator)
            asked = explain_message(self.project, self.source, task="follow_up", target=(1, 7),
                                    question="Explain more about this section?", view="view-chat-1",
                                    request_id="f-1", explanation_key=explained["explanation_key"])
            emit = Collector()
            await orchestrator.handle_explain(asked, emit, "o")
            self.assertEqual(emit.of_type("error"), [], emit.messages)
            answer = emit.of_type("result")[0]
            self.assertEqual(answer["task"], "follow_up")
            self.assertEqual(answer["cache_path"], explained["cache_path"])
            self.assertEqual(answer["question"], "Explain more about this section?")
            self.assertEqual(answer["target"], {"start_line": 1, "end_line": 7})
            self.assertIn("giả lập", answer["answer"])
            self.assertIsNotNone(answer["session_id"])
            self.assertIn("** Question: Explain more about this section?", answer["document"])
            self.assertIn("giả lập", answer["document"])

            # The next explanation of the same file is the same document, with the answer in it.
            emit = Collector()
            await orchestrator.handle_explain(explain_message(self.project, self.source, request_id="e-1"),
                                              emit, "o")
            self.assertEqual(emit.of_type("error"), [], emit.messages)
            result = emit.of_type("result")[0]
            self.assertTrue(result["cache_hit"])
            self.assertEqual(result["explanation_key"], explained["explanation_key"])
            self.assertEqual(result["document"], answer["document"])
            sections = result["sections"]
            self.assertEqual(len(sections), 1)
            self.assertEqual([entry["question"] for entry in sections[0]["followups"]],
                             ["Explain more about this section?"])
            self.assertIn("giả lập", sections[0]["followups"][0]["answer"])

    async def test_question_about_lines_outside_the_explanation_is_refused(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain_file(orchestrator)
            calls_before = len(self._calls())
            asked = explain_message(self.project, self.source, task="follow_up", target=(2, 3),
                                    question="About lines 2 to 3?", view="view-chat-2", request_id="f-2",
                                    explanation_key=explained["explanation_key"])
            emit = Collector()
            await orchestrator.handle_explain(asked, emit, "o")
            self.assertEqual(emit.of_type("error")[0]["code"], "explanation_missing")
            self.assertEqual(len(self._calls()), calls_before, "no model call for a missing section")
            again = Collector()
            await orchestrator.handle_explain(explain_message(self.project, self.source, request_id="e-2"),
                                              again, "o")
            self.assertEqual(again.of_type("result")[0]["sections"][0]["followups"], [])

    async def test_question_is_refused_once_the_explanation_was_cleared(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain_file(orchestrator)
            # The explanation, its source text, the file's versions, and nothing else.
            self.assertEqual(orchestrator.handle_clear_cache()["removed"], 3)
            calls_before = len(self._calls())
            asked = explain_message(self.project, self.source, task="follow_up", target=(1, 7),
                                    question="Still there?", view="view-chat-3", request_id="f-3",
                                    explanation_key=explained["explanation_key"])
            emit = Collector()
            await orchestrator.handle_explain(asked, emit, "o")
        self.assertEqual(emit.of_type("error")[0]["code"], "explanation_missing")
        self.assertEqual(len(self._calls()), calls_before)

    async def test_full_refresh_keeps_the_questions_on_the_same_lines(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain_file(orchestrator)
            asked = explain_message(self.project, self.source, task="follow_up", target=(1, 7),
                                    question="Kept across a full refresh?", view="view-chat-4", request_id="f-4",
                                    explanation_key=explained["explanation_key"])
            await orchestrator.handle_explain(asked, Collector(), "o")

            regenerated = Collector()
            await orchestrator.handle_explain(
                explain_message(self.project, self.source, request_id="e-3", use_cache=False), regenerated, "o")
            result = regenerated.of_type("result")[0]
            self.assertFalse(result["cache_hit"])
            self.assertEqual(result["explanation_key"], explained["explanation_key"])
            self.assertEqual([entry["question"] for entry in result["sections"][0]["followups"]],
                             ["Kept across a full refresh?"])
            self.assertIn("** Question: Kept across a full refresh?", result["document"])


class DeleteQuestionPipelineTests(PipelineCase):
    async def _explain_and_ask(self, orchestrator, question: str) -> tuple[dict, dict]:
        emit = Collector()
        await orchestrator.handle_explain(explain_message(self.project, self.source, request_id="q-0"), emit, "o")
        explained = emit.of_type("result")[0]
        asked = explain_message(self.project, self.source, task="follow_up", target=(1, 7), question=question,
                                view="view-del-chat", request_id="q-1",
                                explanation_key=explained["explanation_key"])
        answer_emit = Collector()
        await orchestrator.handle_explain(asked, answer_emit, "o")
        return explained, answer_emit.of_type("result")[0]

    def _delete(self, explained: dict, question_at: str, request_id: str) -> Collector:
        return explain_message(self.project, self.source, task="delete_question", target=(1, 7),
                               view="view-del-1", request_id=request_id,
                               explanation_key=explained["explanation_key"], question_at=question_at)

    async def test_a_question_is_removed_from_the_explanation_and_its_file(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            explained, answer = await self._explain_and_ask(orchestrator, "A question to delete?")
            calls_before = len(self._calls())
            emit = Collector()
            await orchestrator.handle_explain(self._delete(explained, answer["created_at"], "q-2"), emit, "o")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        result = emit.of_type("result")[0]
        self.assertEqual(result["task"], "delete_question")
        self.assertNotIn("A question to delete?", result["document"])
        self.assertEqual(result["sections"][0]["followups"], [])
        self.assertEqual(len(self._calls()), calls_before, "deleting a question asks Claude nothing")
        self.assertNotIn("A question to delete?", Path(result["cache_path"]).read_text(encoding="utf-8"))

    async def test_a_question_that_is_gone_is_reported_and_nothing_is_written(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            explained, answer = await self._explain_and_ask(orchestrator, "Only once?")
            first = Collector()
            await orchestrator.handle_explain(self._delete(explained, answer["created_at"], "q-3"), first, "o")
            path = Path(first.of_type("result")[0]["cache_path"])
            after_first = path.read_text(encoding="utf-8")
            again = Collector()
            await orchestrator.handle_explain(self._delete(explained, answer["created_at"], "q-4"), again, "o")
        self.assertEqual(again.of_type("error")[0]["code"], "explanation_missing")
        self.assertEqual(path.read_text(encoding="utf-8"), after_first)

    async def test_deleting_without_a_saved_explanation_is_refused(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            emit = Collector()
            request = explain_message(self.project, self.source, task="delete_question", target=(1, 7),
                                      view="view-del-2", request_id="q-5", explanation_key="d" * 64,
                                      question_at="2026-11-22T10:00:00.000001+00:00")
            await orchestrator.handle_explain(request, emit, "o")
        self.assertEqual(emit.of_type("error")[0]["code"], "explanation_missing")
        self.assertEqual(self._calls(), [])


class SummarizeQuestionsPipelineTests(PipelineCase):
    """Several questions about one section or one line are replaced by one question and one answer."""

    async def _explain(self, orchestrator: Orchestrator, request_id: str = "s-0") -> dict:
        emit = Collector()
        await orchestrator.handle_explain(explain_message(self.project, self.source, request_id=request_id), emit, "o")
        return emit.of_type("result")[0]

    async def _ask(self, orchestrator: Orchestrator, explained: dict, question: str, request_id: str,
                   line: int | None = None) -> dict:
        task = "follow_up" if line is None else "follow_up_line"
        extra = {} if line is None else {"line": line}
        asked = explain_message(self.project, self.source, task=task, target=(1, 7), question=question,
                                view="view-sum-chat", request_id=request_id,
                                explanation_key=explained["explanation_key"], **extra)
        emit = Collector()
        await orchestrator.handle_explain(asked, emit, "o")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        return emit.of_type("result")[0]

    def _summarize(self, explained: dict, request_id: str, line: int | None = None) -> dict:
        extra = {} if line is None else {"line": line}
        return explain_message(self.project, self.source, task="summarize_questions", target=(1, 7),
                               view="view-sum-1", request_id=request_id,
                               explanation_key=explained["explanation_key"], **extra)

    async def test_section_questions_become_one_question_and_answer(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            for index, text in enumerate(["What does greet return?", "Does it print anything?", "Who calls it?"]):
                await self._ask(orchestrator, explained, text, f"ask-{index}")
            calls_before = len(self._calls())
            emit = Collector()
            await orchestrator.handle_explain(self._summarize(explained, "sum-1"), emit, "o")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        result = emit.of_type("result")[0]
        self.assertEqual(result["task"], "summarize_questions")
        self.assertEqual(result["removed"], 3)
        self.assertEqual(result["question"], "Tóm tắt 3 câu hỏi")
        self.assertIn("giả lập cho 3 câu hỏi", result["answer"])
        self.assertEqual(len(self._calls()), calls_before + 1, "one model call writes the summary")
        self.assertNotIn("--resume", self._calls()[-1], "the summary does not join the question session")
        self.assertEqual([entry["question"] for entry in result["sections"][0]["followups"]],
                         ["Tóm tắt 3 câu hỏi"])
        for gone in ("What does greet return?", "Does it print anything?", "Who calls it?"):
            self.assertNotIn(gone, result["document"])
        self.assertEqual(Path(result["cache_path"]).read_text(encoding="utf-8"), result["document"])

    async def test_questions_about_one_line_are_summarised_and_other_lines_are_kept(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            await self._ask(orchestrator, explained, "Why line two?", "ask-2a", line=2)
            await self._ask(orchestrator, explained, "What is the docstring?", "ask-2b", line=2)
            await self._ask(orchestrator, explained, "Why line five?", "ask-5", line=5)
            await self._ask(orchestrator, explained, "A section question?", "ask-section")
            emit = Collector()
            await orchestrator.handle_explain(self._summarize(explained, "sum-2", line=2), emit, "o")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        result = emit.of_type("result")[0]
        self.assertEqual((result["removed"], result["line"]), (2, 2))
        followups = result["sections"][0]["followups"]
        self.assertEqual(len(followups), 3)
        by_question = {entry["question"]: entry for entry in followups}
        self.assertEqual(by_question["Tóm tắt 2 câu hỏi"]["line"], 2)
        self.assertEqual(by_question["Why line five?"]["line"], 5)
        self.assertIsNone(by_question["A section question?"]["line"])
        self.assertNotIn("Why line two?", result["document"])
        self.assertNotIn("What is the docstring?", result["document"])

    async def test_diagrams_the_questions_showed_are_kept_with_their_links(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="diagram")):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            first = await self._ask(orchestrator, explained, "Draw the call?", "ask-d1")
            await self._ask(orchestrator, explained, "Draw it again?", "ask-d2")
            folder = Path(first["cache_path"]).parent
            diagrams_before = sorted(path.name for path in folder.glob("*.mmd"))
            self.assertEqual(len(diagrams_before), 2)
            emit = Collector()
            await orchestrator.handle_explain(self._summarize(explained, "sum-3"), emit, "o")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        result = emit.of_type("result")[0]
        self.assertEqual(sorted(path.name for path in folder.glob("*.mmd")), diagrams_before)
        for name in diagrams_before:
            self.assertIn(f"[[file:{name}]", result["document"])

    async def test_fewer_than_two_questions_are_refused_and_nothing_changes(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            asked = await self._ask(orchestrator, explained, "Only one?", "ask-one")
            path = Path(asked["cache_path"])
            before = path.read_text(encoding="utf-8")
            calls_before = len(self._calls())
            emit = Collector()
            await orchestrator.handle_explain(self._summarize(explained, "sum-4"), emit, "o")
        self.assertEqual(emit.of_type("error")[0]["code"], "bad_request")
        self.assertEqual(len(self._calls()), calls_before, "no model call for one question")
        self.assertEqual(path.read_text(encoding="utf-8"), before)

    async def test_an_empty_summary_is_refused_and_the_questions_are_kept(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            await self._ask(orchestrator, explained, "First?", "ask-e1")
            asked = await self._ask(orchestrator, explained, "Second?", "ask-e2")
            path = Path(asked["cache_path"])
            before = path.read_text(encoding="utf-8")
        # The orchestrator reads the fake CLI's mode when it is built, so it is built under this mode.
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="summary_empty")):
            orchestrator, _ = self._orchestrator()
            emit = Collector()
            await orchestrator.handle_explain(self._summarize(explained, "sum-5"), emit, "o")
        self.assertEqual(emit.of_type("error")[0]["code"], "invalid_response")
        self.assertEqual(path.read_text(encoding="utf-8"), before)

    async def test_a_full_refresh_keeps_the_summary_of_a_line(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            await self._ask(orchestrator, explained, "Why line two?", "ask-r1", line=2)
            await self._ask(orchestrator, explained, "What is the docstring?", "ask-r2", line=2)
            emit = Collector()
            await orchestrator.handle_explain(self._summarize(explained, "sum-6", line=2), emit, "o")
            self.assertEqual(emit.of_type("error"), [], emit.messages)
            emit = Collector()
            await orchestrator.handle_explain(explain_message(self.project, self.source, request_id="s-refresh",
                                                              use_cache=False), emit, "o")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        result = emit.of_type("result")[0]
        self.assertIn("Question about line 2", result["document"])
        self.assertIn("Tóm tắt 2 câu hỏi", result["document"])
        self.assertNotIn("Why line two?", result["document"])


class DetailPipelineTests(PipelineCase):
    """A line-by-line detail explanation, run through the orchestrator and the fake CLI."""

    async def _explain(self, orchestrator, source=None, request_id="d-0") -> dict:
        emit = Collector()
        await orchestrator.handle_explain(explain_message(self.project, source or self.source,
                                                          request_id=request_id), emit, "o")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        return emit.of_type("result")[0]

    async def _detail(self, orchestrator, explained: dict, *, source=None, request_id="dt-1",
                      content=None, task="explain_detail", target=(1, 1)) -> Collector:
        emit = Collector()
        request = explain_message(self.project, source or self.source, task=task, request_id=request_id,
                                  view=f"view-detail-{request_id}", explanation_key=explained["explanation_key"],
                                  content=content, target=target)
        await orchestrator.handle_explain(request, emit, "o")
        return emit

    def _split_into_two_sections(self, explained: dict) -> None:
        """Rewrite the saved explanation as two sections, lines 1-3 and 5-6, so one can be explained alone."""
        path = Path(explained["cache_path"])
        doc = parse_document(path.read_text(encoding="utf-8"))
        doc.sections[0].source_end = 3
        doc.sections.append(Section(id="second-s", source_start=5, source_end=6, title="Second",
                                    explanation="Second text."))
        path.write_text(render_document(doc), encoding="utf-8")

    async def test_a_section_detail_covers_only_that_section_and_keeps_the_others(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            self._split_into_two_sections(explained)
            whole = (await self._detail(orchestrator, explained, request_id="whole-1")).of_type("result")[0]
            second_before = whole["sections"][1]["detail"]
            calls_before = len(self._calls())
            emit = await self._detail(orchestrator, explained, request_id="one-1",
                                      task="explain_detail_section", target=(1, 3))
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        result = emit.of_type("result")[0]
        self.assertEqual(result["task"], "explain_detail_section")
        self.assertEqual([entry["line"] for entry in result["sections"][0]["detail"]], [1, 2, 3])
        self.assertEqual(result["sections"][1]["detail"], second_before)
        self.assertEqual(len(self._calls()) - calls_before, 1)

    async def test_a_section_detail_for_lines_the_explanation_does_not_have_says_so(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            self._split_into_two_sections(explained)
            calls_before = len(self._calls())
            emit = await self._detail(orchestrator, explained, task="explain_detail_section", target=(1, 4))
        self.assertEqual(emit.of_type("error")[0]["code"], "explanation_missing")
        self.assertEqual(len(self._calls()), calls_before)

    async def test_every_group_gets_a_line_by_line_detail_stored_in_its_file(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            emit = await self._detail(orchestrator, explained)
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        result = emit.of_type("result")[0]
        self.assertEqual(result["task"], "explain_detail")
        self.assertEqual(result["explanation_key"], explained["explanation_key"])
        # Lines 4 and 7 are blank, so they get no entry.
        detail = result["sections"][0]["detail"]
        self.assertEqual([entry["line"] for entry in detail], [1, 2, 3, 5, 6])
        self.assertEqual(detail[0], {"line": 1, "explanation": "Giải thích dòng 1."})
        self.assertNotIn("code", detail[1])
        self.assertIn("\n  - 1\n    Giải thích dòng 1.\n", result["document"])
        self.assertNotIn("(defun greet (name)", result["document"].split("** Detail explanation", 1)[1])
        self.assertIn("\n** Detail explanation\n", result["document"])
        self.assertIn("\n  - 5\n    Giải thích dòng 5.\n", result["document"])
        self.assertNotIn("(defun add (a b)", result["document"])
        self.assertEqual(Path(result["cache_path"]).read_text(encoding="utf-8"), result["document"])

    async def test_detail_calls_use_their_own_sessions_and_leave_the_question_session_alone(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            session_before = orchestrator._sessions.snapshot()
            await self._detail(orchestrator, explained)
            self.assertEqual(orchestrator._sessions.snapshot(), session_before)
            detail_call = self._calls()[-1]
            self.assertIn("--session-id", detail_call)
            self.assertNotIn("--resume", detail_call)
            self.assertNotEqual(detail_call[detail_call.index("--session-id") + 1],
                                session_before[0]["session_id"])
            asked = explain_message(self.project, self.source, task="follow_up", target=(1, 7),
                                    question="Still the same session?", view="view-detail-chat", request_id="dt-2",
                                    explanation_key=explained["explanation_key"])
            await orchestrator.handle_explain(asked, Collector(), "o")
            question_call = self._calls()[-1]
            self.assertEqual(question_call[question_call.index("--resume") + 1], session_before[0]["session_id"])

    async def test_a_long_group_is_explained_in_calls_of_a_few_dozen_lines(self) -> None:
        long_source = self.project / "lisp" / "long.el"
        long_source.write_text("".join(f"(setq value-{number} {number})\n" for number in range(1, 101)),
                               encoding="utf-8")
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator, source=long_source, request_id="long-0")
            before = len(self._calls())
            emit = await self._detail(orchestrator, explained, source=long_source, request_id="long-1")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        self.assertEqual(len(self._calls()) - before, 3)  # 100 lines in pieces of 34, 33 and 33
        detail = emit.of_type("result")[0]["sections"][0]["detail"]
        self.assertEqual([entry["line"] for entry in detail], list(range(1, 101)))
        self.assertEqual(emit.of_type("progress")[-1]["steps"], {"done": 3, "total": 3})

    async def test_a_line_the_model_leaves_out_says_so(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
        # The orchestrator copies the environment when it is made, so it is made inside the patch.
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="detail_skip")):
            orchestrator, _ = self._orchestrator()
            emit = await self._detail(orchestrator, explained)
        detail = emit.of_type("result")[0]["sections"][0]["detail"]
        self.assertEqual(detail[0], {"line": 1, "explanation": NO_DETAIL_TEXT})
        self.assertEqual(detail[1]["explanation"], "Giải thích dòng 2.")

    async def test_a_detail_answer_without_lines_stores_nothing(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="detail_bad")):
            orchestrator, _ = self._orchestrator()
            emit = await self._detail(orchestrator, explained)
        error = emit.of_type("error")[0]
        self.assertEqual(error["code"], "invalid_response")
        self.assertTrue(error["retryable"])
        self.assertEqual(emit.of_type("result"), [])
        self.assertNotIn("Detail explanation", Path(explained["cache_path"]).read_text(encoding="utf-8"))

    async def test_detail_needs_the_explanation_on_disk(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            emit = Collector()
            await orchestrator.handle_explain(explain_message(self.project, self.source, task="explain_detail",
                                                              request_id="dt-9", view="view-detail-9",
                                                              explanation_key="e" * 64), emit, "o")
        self.assertEqual(emit.of_type("error")[0]["code"], "explanation_missing")
        self.assertEqual(self._calls(), [], "no model call when there is nothing to explain")

    async def test_a_full_refresh_keeps_the_detail_only_while_the_code_is_unchanged(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            detailed = (await self._detail(orchestrator, explained)).of_type("result")[0]

            same = Collector()
            await orchestrator.handle_explain(explain_message(self.project, self.source, request_id="dt-r1",
                                                              use_cache=False), same, "o")
            self.assertEqual(same.of_type("result")[0]["sections"][0]["detail"], detailed["sections"][0]["detail"])

            edited = self.source.read_text(encoding="utf-8").replace("(+ a b)", "(+ a b 0)")
            changed = Collector()
            await orchestrator.handle_explain(explain_message(self.project, self.source, request_id="dt-r2",
                                                              content=edited, use_cache=False), changed, "o")
            self.assertEqual(changed.of_type("result")[0]["sections"][0]["detail"], [])
            self.assertNotIn("Detail explanation", changed.of_type("result")[0]["document"])

    async def _line_question(self, orchestrator, explained: dict, *, line: int, question: str,
                             target=(1, 7), request_id="lq-1", content=None) -> Collector:
        emit = Collector()
        request = explain_message(self.project, self.source, task="follow_up_line", request_id=request_id,
                                  view=f"view-{request_id}", explanation_key=explained["explanation_key"],
                                  target=target, question=question, line=line, content=content)
        await orchestrator.handle_explain(request, emit, "o")
        return emit

    async def test_a_question_about_a_line_is_nested_under_that_line(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            await self._detail(orchestrator, explained)
            emit = await self._line_question(orchestrator, explained, line=1, question="Why line one?")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        result = emit.of_type("result")[0]
        self.assertEqual(result["task"], "follow_up_line")
        document = result["document"]
        self.assertIn("    Question about line 1 (asked ", document)
        self.assertIn("): Why line one?\n", document)
        self.assertLess(document.index("  - 1\n"), document.index("Question about line 1 (asked"))
        self.assertLess(document.index("Question about line 1 (asked"), document.index("  - 2\n"))
        self.assertEqual([(entry["question"], entry["line"]) for entry in result["sections"][0]["followups"]],
                         [("Why line one?", 1)])
        self.assertEqual(Path(result["cache_path"]).read_text(encoding="utf-8"), document)

    async def test_a_question_about_a_line_without_code_is_refused_before_any_call(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            calls_before = len(self._calls())
            emit = await self._line_question(orchestrator, explained, line=4, question="Why blank?")
        self.assertEqual(emit.of_type("error")[0]["code"], "bad_request")
        self.assertEqual(len(self._calls()), calls_before)

    async def test_a_question_about_a_line_outside_its_section_is_refused(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            emit = await self._line_question(orchestrator, explained, line=5, question="Why?", target=(1, 3))
        self.assertEqual(emit.of_type("error")[0]["code"], "bad_request")

    async def test_a_full_refresh_keeps_a_line_question_while_its_line_is_unchanged(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            await self._detail(orchestrator, explained)
            await self._line_question(orchestrator, explained, line=1, question="Why line one?")
            # Line 6 changes, so the detail goes, but line 1 is the same, so its question stays.
            edited = self.source.read_text(encoding="utf-8").replace("(+ a b)", "(+ a b 0)")
            changed = Collector()
            await orchestrator.handle_explain(explain_message(self.project, self.source, request_id="lq-r1",
                                                              content=edited, use_cache=False), changed, "o")
        result = changed.of_type("result")[0]
        self.assertEqual(result["sections"][0]["detail"], [])
        self.assertEqual([(entry["question"], entry["line"]) for entry in result["sections"][0]["followups"]],
                         [("Why line one?", 1)])
        self.assertIn("Question about line 1 (asked ", result["document"])
        self.assertIn("): Why line one?", result["document"])

    async def test_refreshing_a_section_removes_its_line_questions(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            await self._detail(orchestrator, explained)
            await self._line_question(orchestrator, explained, line=1, question="Why line one?")
            refresh = Collector()
            await orchestrator.handle_explain(
                explain_message(self.project, self.source, task="explain_section", target=(1, 7),
                                view="view-lq-refresh", request_id="lq-s1", use_cache=False,
                                explanation_key=explained["explanation_key"]),
                refresh, "o")
        self.assertEqual(refresh.of_type("error"), [], refresh.messages)
        self.assertEqual(refresh.of_type("result")[0]["sections"][0]["followups"], [])
        self.assertNotIn("Why line one?", refresh.of_type("result")[0]["document"])

    async def test_deleting_a_question_about_a_line_removes_it(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            await self._detail(orchestrator, explained)
            asked = (await self._line_question(orchestrator, explained, line=1,
                                               question="Why line one?")).of_type("result")[0]
            emit = Collector()
            await orchestrator.handle_explain(
                explain_message(self.project, self.source, task="delete_question", target=(1, 7),
                                view="view-lq-del", request_id="lq-d1",
                                explanation_key=explained["explanation_key"], question_at=asked["created_at"]),
                emit, "o")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        result = emit.of_type("result")[0]
        self.assertEqual(result["sections"][0]["followups"], [])
        self.assertNotIn("Why line one?", result["document"])
        self.assertIn("  - 1\n", result["document"])

    async def test_questions_and_detail_are_kept_together(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            asked = explain_message(self.project, self.source, task="follow_up", target=(1, 7),
                                    question="Kept with the detail?", view="view-both-1", request_id="both-1",
                                    explanation_key=explained["explanation_key"])
            await orchestrator.handle_explain(asked, Collector(), "o")
            emit = await self._detail(orchestrator, explained)
            detail_result = emit.of_type("result")[0]
            self.assertIn("** Question: Kept with the detail?", detail_result["document"])
            cached = Collector()
            await orchestrator.handle_explain(explain_message(self.project, self.source, request_id="both-2"),
                                              cached, "o")
        result = cached.of_type("result")[0]
        self.assertTrue(result["cache_hit"])
        self.assertEqual(len(result["sections"][0]["detail"]), 5)
        self.assertEqual([entry["question"] for entry in result["sections"][0]["followups"]],
                         ["Kept with the detail?"])


SEQUENCE_SOURCE = (
    "sequenceDiagram\n"
    "    participant Caller\n"
    "    participant Service\n"
    "    Caller->>Service: checkoutUrl()\n"
    "    Service-->>Caller: url\n"
)


class DiagramPipelineTests(PipelineCase):
    async def _explain(self, orchestrator) -> dict:
        emit = Collector()
        await orchestrator.handle_explain(explain_message(self.project, self.source, request_id="d-0"), emit, "o")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        return emit.of_type("result")[0]

    async def _ask(self, orchestrator, explained: dict, question: str, request_id: str) -> Collector:
        section = explained["sections"][0]
        asked = explain_message(self.project, self.source, task="follow_up",
                                target=(section["source_start"], section["source_end"]), question=question,
                                view="view-diagram-chat", request_id=request_id,
                                explanation_key=explained["explanation_key"])
        emit = Collector()
        await orchestrator.handle_explain(asked, emit, "o")
        return emit

    def _folder(self, explained: dict) -> Path:
        return Path(explained["cache_path"]).parent

    def _diagram_files(self, explained: dict) -> list[str]:
        return sorted(path.name for path in self._folder(explained).glob("*.mmd"))

    async def test_a_diagram_is_stored_beside_the_explanation_and_linked_from_the_answer(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="diagram")):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            emit = await self._ask(orchestrator, explained, "Please draw a diagram of checkoutUrl?", "d-1")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        answer = emit.of_type("result")[0]
        self.assertEqual(answer["diagrams"], [{"file": "checkout-url.mmd", "title": "Sequence diagram of checkoutUrl"}])
        self.assertIn("Diagram: [[file:checkout-url.mmd][Sequence diagram of checkoutUrl]]", answer["answer"])
        stored = self._folder(explained) / "checkout-url.mmd"
        self.assertEqual(stored.read_text(encoding="utf-8"), SEQUENCE_SOURCE)
        document = Path(explained["cache_path"]).read_text(encoding="utf-8")
        self.assertIn("[[file:checkout-url.mmd][Sequence diagram of checkoutUrl]]", document)
        self.assertIn("[[file:checkout-url.mmd][Sequence diagram of checkoutUrl]]", answer["document"])
        self.assertNotIn("participant Caller", document, "the explanation holds the link, not the diagram")

    async def test_a_second_diagram_with_the_same_name_gets_its_own_file(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="diagram")):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            await self._ask(orchestrator, explained, "Diagram once?", "d-1")
            emit = await self._ask(orchestrator, explained, "Diagram again?", "d-2")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        self.assertEqual(emit.of_type("result")[0]["diagrams"][0]["file"], "checkout-url-2.mmd")
        self.assertEqual(self._diagram_files(explained), ["checkout-url-2.mmd", "checkout-url.mmd"])

    async def test_an_answer_whose_diagram_is_not_mermaid_is_kept_without_a_file(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="diagram_bad")):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            emit = await self._ask(orchestrator, explained, "Draw it?", "d-1")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        answer = emit.of_type("result")[0]
        self.assertEqual(answer["diagrams"], [])
        self.assertIn("giả lập", answer["answer"])
        self.assertNotIn("[[file:", answer["answer"])
        self.assertEqual(self._diagram_files(explained), [])

    async def test_at_most_three_diagrams_are_stored(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="diagram_many")):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            emit = await self._ask(orchestrator, explained, "Draw the parts?", "d-1")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        self.assertEqual([item["file"] for item in emit.of_type("result")[0]["diagrams"]],
                         ["part-1.mmd", "part-2.mmd", "part-3.mmd"])
        self.assertEqual(self._diagram_files(explained), ["part-1.mmd", "part-2.mmd", "part-3.mmd"])

    async def test_deleting_the_question_removes_its_diagram(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="diagram")):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            answer = (await self._ask(orchestrator, explained, "Draw checkoutUrl?", "d-1")).of_type("result")[0]
            section = explained["sections"][0]
            delete = explain_message(self.project, self.source, task="delete_question",
                                     target=(section["source_start"], section["source_end"]),
                                     view="view-diagram-delete", request_id="d-2",
                                     explanation_key=explained["explanation_key"],
                                     question_at=answer["created_at"])
            emit = Collector()
            await orchestrator.handle_explain(delete, emit, "o")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        self.assertEqual(self._diagram_files(explained), [])
        self.assertNotIn("[[file:", Path(explained["cache_path"]).read_text(encoding="utf-8"))

    async def test_refreshing_the_section_removes_the_diagrams_of_its_questions(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="diagram")):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            await self._ask(orchestrator, explained, "Draw checkoutUrl?", "d-1")
            section = explained["sections"][0]
            refresh = explain_message(self.project, self.source, task="explain_section",
                                      target=(section["source_start"], section["source_end"]),
                                      view="view-diagram-refresh", request_id="d-2", use_cache=False,
                                      explanation_key=explained["explanation_key"])
            emit = Collector()
            await orchestrator.handle_explain(refresh, emit, "o")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        self.assertEqual(self._diagram_files(explained), [])

    async def test_a_full_refresh_keeps_the_diagrams_of_the_questions_it_keeps(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="diagram")):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            await self._ask(orchestrator, explained, "Draw checkoutUrl?", "d-1")
            regenerate = explain_message(self.project, self.source, request_id="d-2", use_cache=False)
            emit = Collector()
            await orchestrator.handle_explain(regenerate, emit, "o")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        self.assertEqual(self._diagram_files(explained), ["checkout-url.mmd"])
        self.assertIn("[[file:checkout-url.mmd]", Path(explained["cache_path"]).read_text(encoding="utf-8"))

    async def test_clearing_the_cache_removes_the_diagrams(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="diagram")):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            await self._ask(orchestrator, explained, "Draw checkoutUrl?", "d-1")
            removed = orchestrator.handle_clear_cache()["removed"]
        # The explanation, its source text, the file's versions, and the diagram.
        self.assertEqual(removed, 4)
        self.assertEqual(self._diagram_files(explained), [])

    async def test_a_diagram_is_removed_when_its_answer_cannot_be_stored(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="diagram")):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            gone = EngineError("explanation_missing", "this explanation is no longer cached")
            with mock.patch.object(Orchestrator, "_edit_section", side_effect=gone):
                emit = await self._ask(orchestrator, explained, "Draw checkoutUrl?", "d-1")
        self.assertEqual([error["code"] for error in emit.of_type("error")], ["explanation_missing"])
        self.assertEqual(self._diagram_files(explained), [], "no file is left without a stored answer")

    async def test_code_links_are_checked_against_the_project_before_they_are_stored(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="links")):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            emit = await self._ask(orchestrator, explained, "Draw the calls?", "d-1")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        self.assertEqual(emit.of_type("result")[0]["diagrams"],
                         [{"file": "checkout-flow.mmd", "title": "Calls from Caller to Service"}])
        text = (self._folder(explained) / "checkout-flow.mmd").read_text(encoding="utf-8")
        jumps = [json.loads(line[len("%% jump "):]) for line in text.splitlines() if line.startswith("%% jump ")]
        # The arrow from Service into Caller had no link that checked out, so it points at Caller's line.
        self.assertEqual(jumps, [
            {"element": "Caller", "file": "lisp/sample.el", "line": 1, "number": 1},
            {"element": "url", "file": "lisp/sample.el", "line": 1, "number": 1, "approximate": True},
        ])
        self.assertIn("participant Caller as [1] Caller", text)
        self.assertIn("Service-->>Caller: [1] url", text)
        self.assertNotIn("[2]", text, "the number of the link that failed is taken off its label")


class ModifyDiagramPipelineTests(PipelineCase):
    async def _diagram(self, orchestrator) -> dict:
        """Explain the file and ask for a diagram; return the explanation."""
        emit = Collector()
        await orchestrator.handle_explain(explain_message(self.project, self.source, request_id="m-0"), emit, "o")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        explained = emit.of_type("result")[0]
        section = explained["sections"][0]
        asked = explain_message(self.project, self.source, task="follow_up",
                                target=(section["source_start"], section["source_end"]),
                                question="Draw checkoutUrl?", view="view-modify-chat", request_id="m-1",
                                explanation_key=explained["explanation_key"])
        answer = Collector()
        await orchestrator.handle_explain(asked, answer, "o")
        self.assertEqual(answer.of_type("error"), [], answer.messages)
        return explained

    def _change(self, explained: dict, diagram: str, question: str, request_id: str) -> dict:
        section = explained["sections"][0]
        return explain_message(self.project, self.source, task="modify_diagram",
                               target=(section["source_start"], section["source_end"]),
                               view="view-modify", request_id=request_id,
                               explanation_key=explained["explanation_key"], question=question, diagram=diagram)

    async def test_a_change_rewrites_the_diagram_and_records_the_question(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="diagram")):
            orchestrator, _ = self._orchestrator()
            explained = await self._diagram(orchestrator)
        folder = Path(explained["cache_path"]).parent
        original = (folder / "checkout-url.mmd").read_text(encoding="utf-8")
        # The orchestrator copies the environment when it is made, so it is made under the change's mode.
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="modify")):
            orchestrator, _ = self._orchestrator()
            emit = Collector()
            await orchestrator.handle_explain(self._change(explained, "checkout-url.mmd", "Add a retry", "m-2"),
                                              emit, "o")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        result = emit.of_type("result")[0]
        self.assertEqual(result["task"], "modify_diagram")
        self.assertEqual(result["diagrams"], [{"file": "checkout-url.mmd", "title": "Flow with a retry"}])
        changed = (folder / "checkout-url.mmd").read_text(encoding="utf-8")
        self.assertIn("[4] retry()", changed)
        self.assertIn('%% jump {"element":"retry()","file":"lisp/sample.el","line":1,"number":4}', changed)
        self.assertNotEqual(changed, original)
        self.assertEqual((folder / "checkout-url.previous.mmd").read_text(encoding="utf-8"), original)
        self.assertIn("Add a retry", result["document"])
        self.assertIn("[[file:checkout-url.mmd][Flow with a retry]]", result["document"])
        self.assertNotIn("participant Caller", result["document"], "the document keeps the link, not the diagram")

    async def test_a_question_about_a_diagram_is_nested_under_its_node_and_the_diagram_is_kept(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="diagram")):
            orchestrator, _ = self._orchestrator()
            explained = await self._diagram(orchestrator)
        folder = Path(explained["cache_path"]).parent
        original = (folder / "checkout-url.mmd").read_text(encoding="utf-8")
        section = explained["sections"][0]
        asked = explain_message(self.project, self.source, task="diagram_question",
                                target=(section["source_start"], section["source_end"]),
                                view="view-ask", request_id="q-2", explanation_key=explained["explanation_key"],
                                question="Who calls it?", diagram="checkout-url.mmd")
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="ok")):
            orchestrator, _ = self._orchestrator()
            emit = Collector()
            await orchestrator.handle_explain(asked, emit, "o")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        result = emit.of_type("result")[0]
        self.assertEqual(result["task"], "diagram_question")
        self.assertEqual(result["diagrams"], [], "the answer is text, so no diagram is drawn")
        self.assertEqual((folder / "checkout-url.mmd").read_text(encoding="utf-8"), original)
        document = result["document"]
        self.assertIn("The checkout service calls it.", document)
        self.assertEqual(document.count("Diagram: [[file:checkout-url.mmd]"), 1, "the link is written once")
        self.assertLess(document.index("*** Diagram: [[file:checkout-url.mmd]["),
                        document.index("**** Question: Who calls it?"))
        stored = parse_document(document)
        self.assertEqual([entry.question for entry in stored.sections[0].followups[0].diagram_followups["checkout-url.mmd"]],
                         ["Who calls it?"])

    async def test_deleting_a_question_about_a_diagram_removes_it_from_under_its_node(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="diagram")):
            orchestrator, _ = self._orchestrator()
            explained = await self._diagram(orchestrator)
        folder = Path(explained["cache_path"]).parent
        section = explained["sections"][0]
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="ok")):
            orchestrator, _ = self._orchestrator()
            asked = explain_message(self.project, self.source, task="diagram_question",
                                    target=(section["source_start"], section["source_end"]),
                                    view="view-ask-del", request_id="q-3",
                                    explanation_key=explained["explanation_key"],
                                    question="Who calls it?", diagram="checkout-url.mmd")
            answer = Collector()
            await orchestrator.handle_explain(asked, answer, "o")
            created = parse_document(answer.of_type("result")[0]["document"]).sections[0] \
                .followups[0].diagram_followups["checkout-url.mmd"][0].created_at
            calls_before = len(self._calls())
            emit = Collector()
            await orchestrator.handle_explain(
                explain_message(self.project, self.source, task="delete_diagram_question",
                                view="view-del-diagram", request_id="dd-1", content="",
                                explanation_key=explained["explanation_key"], question_at=created,
                                diagram="checkout-url.mmd"),
                emit, "o")
            again = Collector()
            await orchestrator.handle_explain(
                explain_message(self.project, self.source, task="delete_diagram_question",
                                view="view-del-diagram", request_id="dd-2", content="",
                                explanation_key=explained["explanation_key"], question_at=created,
                                diagram="checkout-url.mmd"),
                again, "o")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        self.assertEqual(len(self._calls()), calls_before, "deleting calls no model")
        result = emit.of_type("result")[0]
        self.assertEqual(result["task"], "delete_diagram_question")
        self.assertNotIn("Who calls it?", result["document"])
        self.assertIn("Diagram: [[file:checkout-url.mmd]", result["document"], "the node stays")
        self.assertTrue((folder / "checkout-url.mmd").exists(), "the diagram file stays")
        stored = parse_document(result["document"])
        self.assertEqual(stored.sections[0].followups[0].diagram_followups.get("checkout-url.mmd", []), [])
        self.assertEqual(again.of_type("error")[0]["code"], "explanation_missing")

    async def test_a_diagram_the_explanation_does_not_link_to_is_refused(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="diagram")):
            orchestrator, _ = self._orchestrator()
            explained = await self._diagram(orchestrator)
        folder = Path(explained["cache_path"]).parent
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="modify")):
            orchestrator, _ = self._orchestrator()
            emit = Collector()
            await orchestrator.handle_explain(self._change(explained, "other.mmd", "Change it", "m-2"), emit, "o")
        self.assertEqual([error["code"] for error in emit.of_type("error")], ["explanation_missing"])
        self.assertFalse((folder / "other.mmd").exists())

    async def test_an_answer_without_a_valid_diagram_leaves_the_file_as_it_was(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="diagram")):
            orchestrator, _ = self._orchestrator()
            explained = await self._diagram(orchestrator)
        folder = Path(explained["cache_path"]).parent
        original = (folder / "checkout-url.mmd").read_text(encoding="utf-8")
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="modify_none")):
            orchestrator, _ = self._orchestrator()
            emit = Collector()
            await orchestrator.handle_explain(self._change(explained, "checkout-url.mmd", "Change it", "m-2"),
                                              emit, "o")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        result = emit.of_type("result")[0]
        self.assertEqual(result["diagrams"], [])
        self.assertEqual((folder / "checkout-url.mmd").read_text(encoding="utf-8"), original)
        self.assertFalse((folder / "checkout-url.previous.mmd").exists())
        self.assertIn("Nothing in the code calls for a change.", result["document"])

    def test_a_diagram_name_must_be_a_diagram_file_name(self) -> None:
        explained = {"explanation_key": "a" * 64, "sections": [{"source_start": 1, "source_end": 7}]}
        for name in ("../checkout-url.mmd", "checkout-url.org", "folder/x.mmd"):
            with self.assertRaises(BadRequest):
                parse_explain(self._change(explained, name, "Change it", "m-9"))


class SiblingFolderPipelineTests(PipelineCase):
    def setUp(self) -> None:
        super().setUp()
        # self.project is base/project, so its sibling folder is base, and base/frontend is a sibling project.
        self.base = Path(self._tmp.name).resolve()
        self.submit = self.base / "frontend" / "src" / "checkout.ts"
        self.submit.parent.mkdir(parents=True)
        self.submit.write_text("export const x = 1;\nexport function submit() {}\n", encoding="utf-8")
        self._elsewhere = tempfile.TemporaryDirectory()
        self.addCleanup(self._elsewhere.cleanup)
        self.elsewhere = Path(self._elsewhere.name).resolve() / "other.ts"
        self.elsewhere.write_text("export const x = 1;\nexport function submit() {}\n", encoding="utf-8")

    async def test_claude_gets_the_sibling_folder_with_add_dir_and_is_told_about_it(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            emit = Collector()
            await orchestrator.handle_explain(explain_message(self.project, self.source), emit, "o")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        argv = self._calls()[-1]
        self.assertEqual(argv[argv.index("--add-dir") + 1:], [str(self.base)])
        self.assertIn(str(self.base), argv[argv.index("--append-system-prompt") + 1])

    async def test_a_link_into_a_sibling_project_holds_and_one_elsewhere_does_not(self) -> None:
        orchestrator, _ = self._orchestrator()
        request = parse_explain(explain_message(self.project, self.source))

        def link(path: str) -> Link:
            return Link(element="Front end", file=path, line=2, symbol="submit", number=1)

        self.assertTrue(orchestrator._link_holds(request, link(str(self.submit))))
        self.assertTrue(orchestrator._link_holds(request, link("../frontend/src/checkout.ts")))
        relative_elsewhere = os.path.relpath(self.elsewhere, self.project)
        self.assertFalse(orchestrator._link_holds(request, link(relative_elsewhere)))

    def test_nothing_is_readable_beyond_the_project_when_it_sits_in_the_home_folder(self) -> None:
        with mock.patch("pathlib.Path.home", return_value=self.base):
            self.assertEqual(_reading_folders(self.project), ())
        with mock.patch("pathlib.Path.home", return_value=self.base.parent):
            self.assertEqual(_reading_folders(self.project), (self.base,))


class SubprocessEngineTests(unittest.TestCase):
    """Run ``python3 -m engine`` as a real process, the way Emacs starts it."""

    def test_engine_process_serves_and_exits_on_shutdown(self) -> None:
        import socket as socketlib

        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp).resolve()
            project = base / "project"
            project.mkdir()
            source = make_project(project)
            socket_path = base / "e.sock"
            state = base / "state"
            argv = [sys.executable, "-m", "engine", "--socket", str(socket_path), "--state-dir", str(state),
                    "--claude-bin", str(FAKE_CLAUDE), "--drop-env", "ANTHROPIC_API_KEY"]
            env = dict(os.environ)
            env.update(fake_env(base / "fake_sessions.json", None))
            proc = subprocess.Popen(argv, cwd=str(ENGINE_ROOT), env=env,
                                    stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            try:
                deadline = time.monotonic() + 15
                while not socket_path.exists():
                    if proc.poll() is not None or time.monotonic() > deadline:
                        self.fail(f"engine did not start: {proc.stderr.read().decode(errors='replace')}")
                    time.sleep(0.05)
                client = socketlib.socket(socketlib.AF_UNIX, socketlib.SOCK_STREAM)
                client.settimeout(30)
                client.connect(str(socket_path))
                client.sendall(protocol.encode(explain_message(project, source, target=(1, 1))))
                buffer = b""
                result = None
                while result is None:
                    chunk = client.recv(65536)
                    if not chunk:
                        break
                    buffer += chunk
                    for line in buffer.split(b"\n")[:-1]:
                        message = json.loads(line)
                        if message["type"] in ("result", "error"):
                            result = message
                            break
                    buffer = buffer.split(b"\n")[-1]
                self.assertIsNotNone(result)
                self.assertEqual(result["type"], "result", result)
                client.sendall(protocol.encode({"type": "shutdown"}))
                client.close()
                self.assertEqual(proc.wait(timeout=15), 0)
                self.assertFalse(socket_path.exists())
            finally:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait()


def _git_in(root: Path, *args: str) -> None:
    subprocess.run(["git", "-C", str(root), "-c", "user.name=Test", "-c", "user.email=test@example.com",
                    "-c", "commit.gpgsign=false", *args], check=True, capture_output=True)


class ChangedFilesPipelineTests(PipelineCase):
    """The Changed files list through the orchestrator: a whole-file detail adds it, s works it out again."""

    def _start_feature_branch(self) -> None:
        """Make the project a repository with main, and a feature branch that changes the source."""
        _git_in(self.project, "init", "-q", "-b", "main")
        _git_in(self.project, "add", "-A")
        _git_in(self.project, "commit", "-q", "-m", "base")
        _git_in(self.project, "checkout", "-q", "-b", "feature")
        self.source.write_text(self.source.read_text(encoding="utf-8") + "\n;; changed\n", encoding="utf-8")
        _git_in(self.project, "commit", "-q", "-am", "change the source")

    def _commit_new_file(self, name: str) -> None:
        (self.project / name).write_text("new\n", encoding="utf-8")
        _git_in(self.project, "add", "-A")
        _git_in(self.project, "commit", "-q", "-m", f"add {name}")

    async def _explain(self, orchestrator, request_id: str = "g-1", source: Path | None = None,
                       **overrides) -> dict:
        emit = Collector()
        await orchestrator.handle_explain(explain_message(self.project, source or self.source,
                                                          request_id=request_id, **overrides), emit, "o")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        return emit.of_type("result")[0]

    async def _send(self, orchestrator, explained: dict, *, task: str, request_id: str,
                    content: str | None = None, source: Path | None = None) -> Collector:
        emit = Collector()
        await orchestrator.handle_explain(
            explain_message(self.project, source or self.source, task=task, request_id=request_id,
                            view=f"view-{request_id}", explanation_key=explained["explanation_key"],
                            content=content, target=(1, 1)),
            emit, "o")
        return emit

    async def test_a_new_explanation_lists_the_changed_files_at_once(self) -> None:
        self._start_feature_branch()
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
        doc = parse_document(explained["document"])
        self.assertEqual(doc.changed_files, ["lisp/sample.el"])
        self.assertEqual(doc.changed_base, "main")
        self.assertIn("* Changed files · compared with main", explained["document"])
        stored = parse_document(Path(explained["cache_path"]).read_text(encoding="utf-8"))
        self.assertEqual(stored.changed_files, ["lisp/sample.el"])

    async def test_a_full_refresh_adds_the_changed_files_to_an_explanation_that_has_none(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            self.assertIsNone(parse_document(explained["document"]).changed_files)
            self._start_feature_branch()
            refreshed = await self._explain(orchestrator, request_id="g-2", use_cache=False)
        self.assertEqual(parse_document(refreshed["document"]).changed_files, ["lisp/sample.el"])

    async def test_a_whole_file_detail_works_out_the_changed_files_when_there_is_no_list(self) -> None:
        # The explanation is made before the project is a repository, so it has no list yet. The branch
        # then adds a file and leaves the explained one alone, as a detail needs its content unchanged.
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            self.assertIsNone(parse_document(explained["document"]).changed_files)
            _git_in(self.project, "init", "-q", "-b", "main")
            _git_in(self.project, "add", "-A")
            _git_in(self.project, "commit", "-q", "-m", "base")
            _git_in(self.project, "checkout", "-q", "-b", "feature")
            self._commit_new_file("extra.txt")
            emit = await self._send(orchestrator, explained, task="explain_detail", request_id="d-1")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        result = emit.of_type("result")[0]
        doc = parse_document(result["document"])
        self.assertEqual(doc.changed_files, ["extra.txt"])
        self.assertEqual(doc.changed_base, "main")
        stored = parse_document(Path(result["cache_path"]).read_text(encoding="utf-8"))
        self.assertEqual(stored.changed_files, ["extra.txt"])

    async def test_a_whole_file_detail_keeps_a_list_that_is_already_there(self) -> None:
        self._start_feature_branch()
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            await self._send(orchestrator, explained, task="explain_detail", request_id="d-1")
            again = await self._send(orchestrator, explained, task="explain_detail", request_id="d-2")
            self.assertEqual(parse_document(again.of_type("result")[0]["document"]).changed_files, ["lisp/sample.el"],
                             "the same commit keeps its list")
            head = self._head()
            self._commit_new_file("extra.txt")
            moved = await self._send(orchestrator, explained, task="explain_detail", request_id="d-3")
        self.assertEqual(moved.of_type("error"), [], moved.messages)
        self.assertEqual(parse_document(moved.of_type("result")[0]["document"]).changed_files,
                         ["extra.txt", "lisp/sample.el"], "a new commit has its own list")
        self.assertEqual(parse_document(self._store_path(head).read_text(encoding="utf-8")).changed_files,
                         ["lisp/sample.el"], "the earlier commit keeps its list")

    async def test_s_on_the_list_works_it_out_again_and_asks_claude_nothing(self) -> None:
        self._start_feature_branch()
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            await self._send(orchestrator, explained, task="explain_detail", request_id="d-1")
            self._commit_new_file("extra.txt")
            calls_before = len(self._calls())
            emit = await self._send(orchestrator, explained, task="changed_files", request_id="c-1", content="")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        self.assertEqual(len(self._calls()), calls_before)
        result = emit.of_type("result")[0]
        self.assertEqual(result["task"], "changed_files")
        self.assertEqual(parse_document(result["document"]).changed_files, ["extra.txt", "lisp/sample.el"])
        stored = parse_document(Path(result["cache_path"]).read_text(encoding="utf-8"))
        self.assertEqual(stored.changed_files, ["extra.txt", "lisp/sample.el"])

    async def test_a_full_refresh_keeps_the_changed_files(self) -> None:
        self._start_feature_branch()
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            await self._send(orchestrator, explained, task="explain_detail", request_id="d-1")
            refreshed = await self._explain(orchestrator, request_id="g-2", use_cache=False)
        self.assertEqual(parse_document(refreshed["document"]).changed_files, ["lisp/sample.el"])

    async def test_without_git_the_list_is_left_out_and_one_warning_says_why(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            await self._send(orchestrator, explained, task="explain_detail", request_id="d-1")
            emit = await self._send(orchestrator, explained, task="explain_detail", request_id="d-2")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        doc = parse_document(emit.of_type("result")[0]["document"])
        self.assertIsNone(doc.changed_files)
        self.assertEqual([entry["code"] for entry in doc.warnings if entry["code"] == "changed_files"],
                         ["changed_files"])

    async def test_a_branch_with_no_changes_shows_an_empty_list(self) -> None:
        _git_in(self.project, "init", "-q", "-b", "main")
        _git_in(self.project, "add", "-A")
        _git_in(self.project, "commit", "-q", "-m", "base")
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            emit = await self._send(orchestrator, explained, task="explain_detail", request_id="d-1")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        result = emit.of_type("result")[0]
        self.assertEqual(parse_document(result["document"]).changed_files, [])
        self.assertIn("* Changed files · compared with main", result["document"])

    async def test_the_list_needs_the_explanation_on_disk(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            calls_before = len(self._calls())
            emit = Collector()
            await orchestrator.handle_explain(
                explain_message(self.project, self.source, task="changed_files", request_id="c-1",
                                content="", explanation_key="b" * 64),
                emit, "o")
        self.assertEqual(emit.of_type("error")[0]["code"], "explanation_missing")
        self.assertEqual(len(self._calls()), calls_before)


    async def _ask_about_the_change(self, orchestrator, explained: dict, question: str,
                                    request_id: str) -> Collector:
        emit = Collector()
        await orchestrator.handle_explain(
            explain_message(self.project, self.source, task="changed_question", request_id=request_id,
                            view=f"view-{request_id}", explanation_key=explained["explanation_key"],
                            content="", question=question),
            emit, "o")
        return emit

    async def _list_the_changes(self, orchestrator, explained: dict) -> None:
        emit = await self._send(orchestrator, explained, task="changed_files", request_id="c-1", content="")
        self.assertEqual(emit.of_type("error"), [], emit.messages)

    async def test_a_question_about_the_change_is_stored_under_the_list_with_its_diagram(self) -> None:
        self._start_feature_branch()
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="diagram")):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            await self._list_the_changes(orchestrator, explained)
            emit = await self._ask_about_the_change(orchestrator, explained, "How do the changed files relate?",
                                                    "q-1")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        result = emit.of_type("result")[0]
        self.assertEqual(result["task"], "changed_question")
        self.assertEqual(result["diagrams"],
                         [{"file": "checkout-url.mmd", "title": "Sequence diagram of checkoutUrl"}])
        stored = parse_document(Path(result["cache_path"]).read_text(encoding="utf-8"))
        self.assertEqual(stored.changed_files, ["lisp/sample.el"], "the list is kept")
        self.assertEqual(len(stored.changed_answers), 1)
        entry = stored.changed_answers[0]
        self.assertEqual((entry.title, entry.file, entry.question),
                         ("Sequence diagram of checkoutUrl", "checkout-url.mmd", "How do the changed files relate?"))
        self.assertIn("Diagram: [[file:checkout-url.mmd][Sequence diagram of checkoutUrl]]", entry.answer)
        document = Path(result["cache_path"]).read_text(encoding="utf-8")
        self.assertIn("** Diagrams\n*** Sequence diagram of checkoutUrl\n", document)
        self.assertEqual(stored.sections[0].followups, [], "the question is not about a section")
        stored_diagram = Path(explained["cache_path"]).parent / "checkout-url.mmd"
        stored_text = stored_diagram.read_text(encoding="utf-8")
        self.assertIn("sequenceDiagram", stored_text)
        # The flow numbers its messages in run order, and links the changed file it shows.
        self.assertIn("    autonumber\n", stored_text)
        self.assertIn('%% jump {"element":"Caller","file":"lisp/sample.el","line":1,"number":1}', stored_text)

    async def test_a_question_about_a_diagram_under_the_list_is_kept_in_the_store(self) -> None:
        self._start_feature_branch()
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="diagram")):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            await self._list_the_changes(orchestrator, explained)
            listed = await self._ask_about_the_change(orchestrator, explained,
                                                      "How do the changed files relate?", "q-1")
            file = listed.of_type("result")[0]["diagrams"][0]["file"]
            asked = explain_message(self.project, self.source, task="diagram_question", view="view-ask",
                                    request_id="q-2", explanation_key=explained["explanation_key"],
                                    question="Who calls it?", diagram=file)
            emit = Collector()
            await orchestrator.handle_explain(asked, emit, "o")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        result = emit.of_type("result")[0]
        self.assertEqual(result["task"], "diagram_question")
        document = result["document"]
        self.assertIn("** Diagrams\n*** Sequence diagram of checkoutUrl\n", document)
        self.assertLess(document.index("*** Sequence diagram of checkoutUrl\n"),
                        document.index("**** Question: Who calls it?"))
        (store,) = list(self.state.rglob("changed_files.org"))
        held = parse_document(store.read_text(encoding="utf-8")).changed_answers[0]
        self.assertEqual([entry.question for entry in held.followups], ["Who calls it?"])

    async def test_a_change_to_a_diagram_under_the_list_rewrites_it_and_nests_the_change(self) -> None:
        self._start_feature_branch()
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="diagram")):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            await self._list_the_changes(orchestrator, explained)
            listed = await self._ask_about_the_change(orchestrator, explained,
                                                      "How do the changed files relate?", "q-1")
            listed_result = listed.of_type("result")[0]
            file = listed_result["diagrams"][0]["file"]
        folder = Path(listed_result["cache_path"]).parent
        original = (folder / file).read_text(encoding="utf-8")
        change = explain_message(self.project, self.source, task="modify_diagram", view="view-change",
                                 request_id="m-2", explanation_key=explained["explanation_key"],
                                 question="Add a retry", diagram=file)
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="modify")):
            orchestrator, _ = self._orchestrator()
            emit = Collector()
            await orchestrator.handle_explain(change, emit, "o")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        result = emit.of_type("result")[0]
        self.assertEqual(result["task"], "modify_diagram")
        changed = (folder / file).read_text(encoding="utf-8")
        self.assertNotEqual(changed, original)
        self.assertIn("[4] retry()", changed)
        # The change is written to the store first; the explanation's copy takes it from there.
        store_folder = self._store_path().parent
        self.assertEqual((store_folder / file).read_text(encoding="utf-8"), changed)
        previous = file[: -len(".mmd")] + ".previous.mmd"
        self.assertEqual((store_folder / previous).read_text(encoding="utf-8"), original)
        document = result["document"]
        self.assertLess(document.index("*** Sequence diagram of checkoutUrl\n"),
                        document.index("**** Question: Add a retry"))
        (store,) = list(self.state.rglob("changed_files.org"))
        held = parse_document(store.read_text(encoding="utf-8")).changed_answers[0]
        self.assertEqual([entry.question for entry in held.followups], ["Add a retry"])

    async def test_a_saved_explanation_takes_the_store_list_and_answers_when_it_is_shown(self) -> None:
        self._start_feature_branch()
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="diagram")):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            await self._list_the_changes(orchestrator, explained)
            other = self._add_other_file("lisp/other.el")
            elsewhere = await self._explain(orchestrator, request_id="g-2", source=other)
            await self._ask_about_the_change(orchestrator, explained, "Where?", "q-1")
            shown = await self._send(orchestrator, elsewhere, task="sync_changed", request_id="y-1",
                                     content="", source=other)
        self.assertEqual(shown.of_type("error"), [], shown.messages)
        result = shown.of_type("result")[0]
        self.assertEqual(result["task"], "sync_changed")
        self.assertEqual([entry.question for entry in parse_document(result["document"]).changed_answers],
                         ["Where?"])
        self.assertEqual(self._diagram_names(result), ["checkout-url.mmd"])
        stored = parse_document(Path(elsewhere["cache_path"]).read_text(encoding="utf-8"))
        self.assertEqual([entry.question for entry in stored.changed_answers], ["Where?"])

    async def test_a_saved_explanation_served_from_the_cache_takes_the_store_list(self) -> None:
        self._start_feature_branch()
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="diagram")):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            await self._list_the_changes(orchestrator, explained)
            other = self._add_other_file("lisp/other.el")
            await self._explain(orchestrator, request_id="g-2", source=other)
            await self._ask_about_the_change(orchestrator, explained, "Where?", "q-1")
            again = await self._explain(orchestrator, request_id="g-3", source=other)
        self.assertTrue(again["cache_hit"])
        self.assertEqual([entry.question for entry in parse_document(again["document"]).changed_answers],
                         ["Where?"])

    async def test_a_change_to_a_diagram_under_the_list_reaches_another_explanation_on_sync(self) -> None:
        self._start_feature_branch()
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="diagram")):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            await self._list_the_changes(orchestrator, explained)
            listed = await self._ask_about_the_change(orchestrator, explained, "How?", "q-1")
            file = listed.of_type("result")[0]["diagrams"][0]["file"]
            other = self._add_other_file("lisp/other.el")
            elsewhere = await self._explain(orchestrator, request_id="g-2", source=other)
            first = await self._send(orchestrator, elsewhere, task="sync_changed", request_id="y-1",
                                     content="", source=other)
        self.assertEqual(first.of_type("error"), [], first.messages)
        copy = Path(elsewhere["cache_path"]).parent / file
        self.assertTrue(copy.exists(), "the first sync copies the diagram into the other explanation")
        change = explain_message(self.project, self.source, task="modify_diagram", view="view-change",
                                 request_id="m-2", explanation_key=explained["explanation_key"],
                                 question="Add a retry", diagram=file)
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="modify")):
            orchestrator, _ = self._orchestrator()
            emit = Collector()
            await orchestrator.handle_explain(change, emit, "o")
            self.assertEqual(emit.of_type("error"), [], emit.messages)
            second = await self._send(orchestrator, elsewhere, task="sync_changed", request_id="y-2",
                                      content="", source=other)
        self.assertEqual(second.of_type("error"), [], second.messages)
        self.assertIn("[4] retry()", copy.read_text(encoding="utf-8"))
        self.assertIn("Add a retry", second.of_type("result")[0]["document"])

    async def test_deleting_a_question_about_a_diagram_under_the_list_removes_it_from_the_store(self) -> None:
        self._start_feature_branch()
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="diagram")):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            await self._list_the_changes(orchestrator, explained)
            listed = await self._ask_about_the_change(orchestrator, explained,
                                                      "How do the changed files relate?", "q-1")
            file = listed.of_type("result")[0]["diagrams"][0]["file"]
            asked = Collector()
            await orchestrator.handle_explain(
                explain_message(self.project, self.source, task="diagram_question", view="view-ask-list",
                                request_id="q-2", explanation_key=explained["explanation_key"],
                                question="Who calls it?", diagram=file),
                asked, "o")
            created = parse_document(asked.of_type("result")[0]["document"]).changed_answers[0] \
                .followups[0].created_at
            calls_before = len(self._calls())
            emit = Collector()
            await orchestrator.handle_explain(
                explain_message(self.project, self.source, task="delete_diagram_question", view="view-del-list",
                                request_id="dd-1", content="", explanation_key=explained["explanation_key"],
                                question_at=created, diagram=file),
                emit, "o")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        self.assertEqual(len(self._calls()), calls_before, "deleting calls no model")
        result = emit.of_type("result")[0]
        self.assertNotIn("Who calls it?", result["document"])
        self.assertEqual(len(parse_document(result["document"]).changed_answers), 1, "the answer stays")
        (store,) = list(self.state.rglob("changed_files.org"))
        held = parse_document(store.read_text(encoding="utf-8")).changed_answers[0]
        self.assertEqual(held.followups, [], "the store no longer has the question")

    async def test_a_second_diagram_gets_its_own_file_and_entry(self) -> None:
        self._start_feature_branch()
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="diagram")):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            await self._list_the_changes(orchestrator, explained)
            await self._ask_about_the_change(orchestrator, explained, "First?", "q-1")
            emit = await self._ask_about_the_change(orchestrator, explained, "Second?", "q-2")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        stored = parse_document(Path(emit.of_type("result")[0]["cache_path"]).read_text(encoding="utf-8"))
        self.assertEqual([(entry.question, entry.file) for entry in stored.changed_answers],
                         [("First?", "checkout-url.mmd"), ("Second?", "checkout-url-2.mmd")])

    async def test_an_answer_without_a_diagram_is_headed_by_the_question(self) -> None:
        self._start_feature_branch()
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            await self._list_the_changes(orchestrator, explained)
            emit = await self._ask_about_the_change(orchestrator, explained, "Is anything risky?", "q-1")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        result = emit.of_type("result")[0]
        self.assertEqual(result["diagrams"], [])
        stored = parse_document(Path(result["cache_path"]).read_text(encoding="utf-8"))
        self.assertEqual([(entry.title, entry.file) for entry in stored.changed_answers],
                         [("Is anything risky?", "")])
        self.assertEqual(list(Path(explained["cache_path"]).parent.glob("*.mmd")), [])

    async def test_a_changed_question_links_its_numbered_boxes_to_the_listed_files(self) -> None:
        self._start_feature_branch()
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="changed_links")):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            await self._list_the_changes(orchestrator, explained)
            emit = await self._ask_about_the_change(orchestrator, explained, "How do the files link?", "q-1")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        result = emit.of_type("result")[0]
        self.assertEqual(result["diagrams"], [{"file": "changed-flow.mmd", "title": "How the changed files link"}])
        stored = (Path(explained["cache_path"]).parent / "changed-flow.mmd").read_text(encoding="utf-8")
        # The listed file is linked by number at its first line, with no symbol.
        self.assertIn('%% jump {"element":"A","file":"lisp/sample.el","line":1,"number":1}', stored)
        self.assertIn('A["[1] sample.el"]', stored)
        # The unlisted file has no link, so its number is taken off its box.
        self.assertNotIn('"number":2', stored)
        self.assertIn('B["elsewhere.el"]', stored)

    async def test_a_flow_that_breaks_a_rule_is_asked_for_again_once_and_then_kept(self) -> None:
        self._start_feature_branch()
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="flow_retry")):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            await self._list_the_changes(orchestrator, explained)
            calls_before = len(self._calls())
            emit = await self._ask_about_the_change(orchestrator, explained, "How do the changed files relate?",
                                                    "q-1")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        self.assertEqual(len(self._calls()) - calls_before, 2, "the first answer broke a rule, so it is asked again")
        result = emit.of_type("result")[0]
        self.assertEqual(result["diagrams"], [{"file": "checkout-url.mmd", "title": "Sequence diagram of checkoutUrl"}])
        self.assertNotIn("No flow diagram was kept", result["answer"])

    async def test_a_flow_that_is_right_is_asked_for_only_once(self) -> None:
        self._start_feature_branch()
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="diagram")):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            await self._list_the_changes(orchestrator, explained)
            calls_before = len(self._calls())
            emit = await self._ask_about_the_change(orchestrator, explained, "How do the changed files relate?",
                                                    "q-1")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        self.assertEqual(len(self._calls()) - calls_before, 1)
        self.assertEqual(len(emit.of_type("result")[0]["diagrams"]), 1)

    async def test_a_flow_that_still_breaks_a_rule_is_not_kept_and_the_answer_says_why(self) -> None:
        self._start_feature_branch()
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="flow_never")):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            await self._list_the_changes(orchestrator, explained)
            calls_before = len(self._calls())
            emit = await self._ask_about_the_change(orchestrator, explained, "How do the changed files relate?",
                                                    "q-1")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        self.assertEqual(len(self._calls()) - calls_before, 2)
        result = emit.of_type("result")[0]
        self.assertEqual(result["diagrams"], [])
        self.assertIn("No flow diagram was kept: an arrow has no step number in its label", result["answer"])
        self.assertEqual(self._store_diagram_names(), [], "no diagram file is written")

    async def test_a_change_to_a_flow_that_breaks_a_rule_keeps_the_diagram_as_it_was(self) -> None:
        self._start_feature_branch()
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="diagram")):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            await self._list_the_changes(orchestrator, explained)
            listed = await self._ask_about_the_change(orchestrator, explained,
                                                      "How do the changed files relate?", "q-1")
            file = listed.of_type("result")[0]["diagrams"][0]["file"]
        folder = self._store_path().parent
        original = (folder / file).read_text(encoding="utf-8")
        change = explain_message(self.project, self.source, task="modify_diagram", view="view-change",
                                 request_id="m-2", explanation_key=explained["explanation_key"],
                                 question="Add a retry", diagram=file)
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="flow_never")):
            orchestrator, _ = self._orchestrator()
            calls_before = len(self._calls())
            emit = Collector()
            await orchestrator.handle_explain(change, emit, "o")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        self.assertEqual(len(self._calls()) - calls_before, 2)
        result = emit.of_type("result")[0]
        self.assertEqual((folder / file).read_text(encoding="utf-8"), original)
        self.assertFalse((folder / file.replace(".mmd", ".previous.mmd")).exists())
        self.assertIn("The diagram is unchanged: an arrow has no step number in its label", result["answer"])

    async def _change_listed_flow(self, mode: str) -> tuple[Collector, Path, str, int]:
        """Draw the flow of the change under the list, then change it with the fake CLI in MODE.

        Returns the change's emit, the store folder, the diagram's file name, and the model calls the change made.
        """
        self._start_feature_branch()
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="diagram")):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            await self._list_the_changes(orchestrator, explained)
            listed = await self._ask_about_the_change(orchestrator, explained,
                                                      "How do the changed files relate?", "q-1")
            file = listed.of_type("result")[0]["diagrams"][0]["file"]
        change = explain_message(self.project, self.source, task="modify_diagram", view="view-change",
                                 request_id="m-2", explanation_key=explained["explanation_key"],
                                 question="Change the flow", diagram=file)
        calls_before = len(self._calls())
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode=mode)):
            orchestrator, _ = self._orchestrator()
            emit = Collector()
            await orchestrator.handle_explain(change, emit, "o")
        return emit, self._store_path().parent, file, len(self._calls()) - calls_before

    async def test_a_change_carries_over_the_link_of_a_box_it_keeps(self) -> None:
        emit, folder, file, calls = await self._change_listed_flow("modify_carry")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        self.assertEqual(calls, 1, "the carried link needs no second answer")
        stored = (folder / file).read_text(encoding="utf-8")
        self.assertIn("participant Caller as [1] sample.el", stored)
        self.assertIn('%% jump {"element":"Caller","file":"lisp/sample.el","line":1,"number":1}', stored)
        self.assertIn('%% jump {"element":"Service","file":"lisp/sample.el","line":1,"number":2}', stored)
        self.assertNotIn("Some diagram details", emit.of_type("result")[0]["answer"])

    async def test_a_change_asks_again_for_a_box_that_names_a_file_and_has_no_link(self) -> None:
        emit, folder, file, calls = await self._change_listed_flow("modify_gap")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        self.assertEqual(calls, 2, "the box that names a file had no link, so the answer is asked again")
        stored = (folder / file).read_text(encoding="utf-8")
        self.assertIn('%% jump {"element":"Config","file":"lisp/sample.el","line":1,"number":2}', stored)
        self.assertNotIn("Some diagram details", emit.of_type("result")[0]["answer"])

    async def test_a_change_says_which_links_it_could_not_keep(self) -> None:
        emit, folder, file, calls = await self._change_listed_flow("modify_bad_link")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        self.assertEqual(calls, 2)
        result = emit.of_type("result")[0]
        self.assertIn("Some diagram details are missing: these links did not match the project: Service.",
                      result["answer"])
        stored = (folder / file).read_text(encoding="utf-8")
        self.assertIn('%% jump {"element":"Caller","file":"lisp/sample.el","line":1,"number":1}', stored)
        self.assertNotIn('"element":"Service"', stored)

    def _write_screen(self) -> None:
        """A screen file that the project tracks, with the text of its button and its dialog."""
        folder = self.project / "ui"
        folder.mkdir(exist_ok=True)
        (folder / "ProcessPayments.tsx").write_text(
            "export const ProcessPayments = () => (\n"
            '  <Modal title="Process payments"><Button>Automated payment</Button></Modal>\n'
            ");\n", encoding="utf-8")

    async def _ask_with_mode(self, mode: str) -> tuple[Collector, int]:
        """Draw the flow of the change, then ask about it with the fake CLI in MODE. Returns the answer and its model calls."""
        self._write_screen()
        self._start_feature_branch()
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="diagram")):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            await self._list_the_changes(orchestrator, explained)
        calls_before = len(self._calls())
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode=mode)):
            orchestrator, _ = self._orchestrator()
            emit = await self._ask_about_the_change(orchestrator, explained, "How does the payment start?", "q-2")
        return emit, len(self._calls()) - calls_before

    async def test_a_flow_names_the_button_of_a_screen_once_asked_again(self) -> None:
        emit, calls = await self._ask_with_mode("ui_gap")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        self.assertEqual(calls, 2, "the arrow out of the screen named no button, so the answer is asked again")
        result = emit.of_type("result")[0]
        self.assertNotIn("Some diagram details", result["answer"])
        stored = (self._store_path().parent / result["diagrams"][0]["file"]).read_text(encoding="utf-8")
        self.assertIn("#quot;Automated payment#quot;", stored)

    async def test_a_flow_names_a_button_the_project_holds_and_is_asked_once(self) -> None:
        emit, calls = await self._ask_with_mode("ui_ok")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        self.assertEqual(calls, 1)
        self.assertNotIn("Some diagram details", emit.of_type("result")[0]["answer"])

    async def test_a_flow_keeps_a_button_the_project_does_not_hold_with_a_note(self) -> None:
        emit, calls = await self._ask_with_mode("ui_unknown")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        self.assertEqual(calls, 2)
        result = emit.of_type("result")[0]
        self.assertIn('Some diagram details are missing: the text "Nonexistent button" does not appear in the project.',
                      result["answer"])
        self.assertEqual(len(result["diagrams"]), 1, "the diagram is kept, with the note")

    async def test_a_change_names_the_button_of_a_screen_once_asked_again(self) -> None:
        self._write_screen()
        emit, folder, file, calls = await self._change_listed_flow("modify_ui_gap")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        self.assertEqual(calls, 2, "the arrow out of the screen named no button, so the answer is asked again")
        stored = (folder / file).read_text(encoding="utf-8")
        self.assertIn("#quot;Automated payment#quot;", stored)
        self.assertNotIn("Some diagram details", emit.of_type("result")[0]["answer"])

    async def test_a_change_keeps_a_button_the_project_does_not_hold_with_a_note(self) -> None:
        self._write_screen()
        emit, folder, file, calls = await self._change_listed_flow("modify_ui_unknown")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        self.assertEqual(calls, 2)
        result = emit.of_type("result")[0]
        self.assertIn('the text "Nonexistent button" does not appear in the project', result["answer"])
        self.assertIn("Nonexistent button", (folder / file).read_text(encoding="utf-8"))

    async def _delete_answer(self, orchestrator, explained: dict, created: str, file: str,
                             request_id: str) -> Collector:
        extra = {"diagram": file} if file else {}
        emit = Collector()
        await orchestrator.handle_explain(
            explain_message(self.project, self.source, task="delete_changed_answer", request_id=request_id,
                            view=f"view-{request_id}", explanation_key=explained["explanation_key"],
                            content="", question_at=created, **extra),
            emit, "o")
        return emit

    async def test_deleting_a_diagram_answer_removes_its_entry_and_its_diagram_file(self) -> None:
        self._start_feature_branch()
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="diagram")):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            await self._list_the_changes(orchestrator, explained)
            asked = await self._ask_about_the_change(orchestrator, explained, "How do they relate?", "q-1")
            entry = parse_document(asked.of_type("result")[0]["document"]).changed_answers[0]
            calls_before = len(self._calls())
            emit = await self._delete_answer(orchestrator, explained, entry.created_at, entry.file, "d-1")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        self.assertEqual(len(self._calls()), calls_before, "deleting calls no model")
        result = emit.of_type("result")[0]
        self.assertEqual(result["task"], "delete_changed_answer")
        stored = parse_document(Path(result["cache_path"]).read_text(encoding="utf-8"))
        self.assertEqual(stored.changed_answers, [])
        self.assertEqual(stored.changed_files, ["lisp/sample.el"], "the list is kept")
        self.assertNotIn("** Diagrams", result["document"])
        self.assertFalse((Path(explained["cache_path"]).parent / entry.file).exists())

    async def test_deleting_one_of_two_answers_keeps_the_other_and_its_file(self) -> None:
        self._start_feature_branch()
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="diagram")):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            await self._list_the_changes(orchestrator, explained)
            await self._ask_about_the_change(orchestrator, explained, "First?", "q-1")
            second = await self._ask_about_the_change(orchestrator, explained, "Second?", "q-2")
            kept = parse_document(second.of_type("result")[0]["document"]).changed_answers
            first = kept[0]
            emit = await self._delete_answer(orchestrator, explained, first.created_at, first.file, "d-1")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        stored = parse_document(Path(emit.of_type("result")[0]["cache_path"]).read_text(encoding="utf-8"))
        self.assertEqual([(entry.question, entry.file) for entry in stored.changed_answers],
                         [("Second?", "checkout-url-2.mmd")])
        folder = Path(explained["cache_path"]).parent
        self.assertFalse((folder / "checkout-url.mmd").exists())
        self.assertTrue((folder / "checkout-url-2.mmd").exists())

    async def test_deleting_a_text_answer_needs_no_diagram(self) -> None:
        self._start_feature_branch()
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            await self._list_the_changes(orchestrator, explained)
            asked = await self._ask_about_the_change(orchestrator, explained, "Is anything risky?", "q-1")
            entry = parse_document(asked.of_type("result")[0]["document"]).changed_answers[0]
            emit = await self._delete_answer(orchestrator, explained, entry.created_at, "", "d-1")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        stored = parse_document(Path(emit.of_type("result")[0]["cache_path"]).read_text(encoding="utf-8"))
        self.assertEqual(stored.changed_answers, [])

    async def test_an_answer_saved_with_the_earlier_file_property_is_deleted_too(self) -> None:
        self._start_feature_branch()
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="diagram")):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            await self._list_the_changes(orchestrator, explained)
            asked = await self._ask_about_the_change(orchestrator, explained, "Saved before?", "q-1")
            entry = parse_document(asked.of_type("result")[0]["document"]).changed_answers[0]
            # Make the saved explanation look as an earlier version wrote it.
            cache_file = Path(explained["cache_path"])
            cache_file.write_text(cache_file.read_text(encoding="utf-8").replace(":DIAGRAM:", ":FILE:"),
                                  encoding="utf-8")
            emit = await self._delete_answer(orchestrator, explained, entry.created_at, "", "d-1")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        stored = parse_document(Path(emit.of_type("result")[0]["cache_path"]).read_text(encoding="utf-8"))
        self.assertEqual(stored.changed_answers, [])
        self.assertFalse((cache_file.parent / "checkout-url.mmd").exists(),
                         "the diagram's file goes with its link")

    async def test_an_answer_that_is_not_there_is_not_deleted(self) -> None:
        self._start_feature_branch()
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="diagram")):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            await self._list_the_changes(orchestrator, explained)
            await self._ask_about_the_change(orchestrator, explained, "Kept?", "q-1")
            before = Path(explained["cache_path"]).read_text(encoding="utf-8")
            emit = await self._delete_answer(orchestrator, explained, "2000-01-01T00:00:00+00:00",
                                             "checkout-url.mmd", "d-1")
        self.assertEqual(emit.of_type("error")[0]["code"], "explanation_missing")
        self.assertEqual(Path(explained["cache_path"]).read_text(encoding="utf-8"), before)

    async def test_a_question_needs_the_list_to_be_worked_out_first(self) -> None:
        # The explanation is made before the project is a repository, so it has no list yet.
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            self._start_feature_branch()
            calls_before = len(self._calls())
            emit = await self._ask_about_the_change(orchestrator, explained, "How?", "q-1")
        self.assertEqual(emit.of_type("error")[0]["code"], "explanation_missing")
        self.assertEqual(len(self._calls()), calls_before, "no model call without the list")

    def _add_other_file(self, relpath: str) -> Path:
        """Make another source file in the project, with the sample's text."""
        path = self.project / relpath
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(self.source.read_text(encoding="utf-8"), encoding="utf-8")
        return path

    def _diagram_names(self, result: dict) -> list[str]:
        return sorted(path.name for path in Path(result["cache_path"]).parent.glob("*.mmd"))

    async def test_a_new_explanation_collects_the_answers_of_the_other_explanations(self) -> None:
        self._start_feature_branch()
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="diagram")):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            await self._list_the_changes(orchestrator, explained)
            await self._ask_about_the_change(orchestrator, explained, "How do they relate?", "q-1")
            other = self._add_other_file("lisp/other.el")
            created = await self._explain(orchestrator, request_id="g-2", source=other)
        doc = parse_document(created["document"])
        self.assertEqual([(entry.question, entry.file) for entry in doc.changed_answers],
                         [("How do they relate?", "checkout-url.mmd")])
        self.assertIn("[[file:checkout-url.mmd]", created["document"])
        self.assertEqual(self._diagram_names(created), ["checkout-url.mmd"])
        copied = (Path(created["cache_path"]).parent / "checkout-url.mmd").read_text(encoding="utf-8")
        original = (Path(explained["cache_path"]).parent / "checkout-url.mmd").read_text(encoding="utf-8")
        self.assertEqual(copied, original)

    async def test_s_and_d_on_the_list_collect_the_answers_asked_in_another_explanation(self) -> None:
        self._start_feature_branch()
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="diagram")):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            other = self._add_other_file("lisp/other.el")
            elsewhere = await self._explain(orchestrator, request_id="g-2", source=other)
            self.assertEqual(parse_document(elsewhere["document"]).changed_answers, [])
            await self._ask_about_the_change(orchestrator, explained, "Asked first?", "q-1")
            detailed = await self._send(orchestrator, elsewhere, task="explain_detail", request_id="d-1",
                                        source=other)
            self.assertEqual(detailed.of_type("error"), [], detailed.messages)
            await self._ask_about_the_change(orchestrator, explained, "Asked second?", "q-2")
            listed = await self._send(orchestrator, elsewhere, task="changed_files", request_id="c-1",
                                      content="", source=other)
        self.assertEqual(listed.of_type("error"), [], listed.messages)
        self.assertEqual([entry.question for entry in parse_document(detailed.of_type("result")[0]["document"])
                          .changed_answers], ["Asked first?"])
        self.assertEqual([entry.question for entry in parse_document(listed.of_type("result")[0]["document"])
                          .changed_answers], ["Asked first?", "Asked second?"])
        stored = parse_document(Path(elsewhere["cache_path"]).read_text(encoding="utf-8"))
        self.assertEqual([entry.question for entry in stored.changed_answers], ["Asked first?", "Asked second?"])

    async def test_a_copied_diagram_takes_a_free_name_in_the_folder_and_its_link_follows(self) -> None:
        self._start_feature_branch()
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="diagram")):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            await self._list_the_changes(orchestrator, explained)
            await self._ask_about_the_change(orchestrator, explained, "First?", "q-1")
            english = await self._explain(orchestrator, request_id="g-2", explain_language="English")
        self.assertNotEqual(english["explanation_key"], explained["explanation_key"])
        doc = parse_document(english["document"])
        self.assertEqual([(entry.question, entry.file) for entry in doc.changed_answers],
                         [("First?", "checkout-url-2.mmd")])
        self.assertIn("[[file:checkout-url-2.mmd]", english["document"])
        self.assertNotIn("[[file:checkout-url.mmd]", english["document"])
        self.assertEqual(self._diagram_names(english), ["checkout-url-2.mmd", "checkout-url.mmd"])

    async def test_an_answer_without_a_diagram_is_collected_too(self) -> None:
        self._start_feature_branch()
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            await self._list_the_changes(orchestrator, explained)
            await self._ask_about_the_change(orchestrator, explained, "Only text?", "q-1")
            other = self._add_other_file("lisp/other.el")
            created = await self._explain(orchestrator, request_id="g-2", source=other)
        doc = parse_document(created["document"])
        self.assertEqual([(entry.question, entry.file) for entry in doc.changed_answers], [("Only text?", "")])

    async def test_an_answer_whose_diagram_file_is_missing_is_left_out(self) -> None:
        self._start_feature_branch()
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="diagram")):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            await self._list_the_changes(orchestrator, explained)
            await self._ask_about_the_change(orchestrator, explained, "Lost?", "q-1")
            (self._store_path().parent / "checkout-url.mmd").unlink()
            other = self._add_other_file("lisp/other.el")
            created = await self._explain(orchestrator, request_id="g-2", source=other)
        self.assertEqual(parse_document(created["document"]).changed_answers, [])
        self.assertEqual(self._diagram_names(created), [])

    def _head(self) -> str:
        return subprocess.run(["git", "-C", str(self.project), "rev-parse", "HEAD"], capture_output=True,
                              text=True, check=True).stdout.strip()

    def _store_path(self, head: str | None = None) -> Path:
        """The Changed files store of a commit (HEAD by default): the file in that commit's folder."""
        commit = head or self._head()
        return self.state / "cache" / project_folder(str(self.project)) / "commits" / commit / "changed_files.org"

    async def test_deleting_an_answer_removes_its_copies_from_the_other_explanations(self) -> None:
        self._start_feature_branch()
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="diagram")):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            await self._list_the_changes(orchestrator, explained)
            asked = await self._ask_about_the_change(orchestrator, explained, "How?", "q-1")
            entry = parse_document(asked.of_type("result")[0]["document"]).changed_answers[0]
            other = self._add_other_file("lisp/other.el")
            elsewhere = await self._explain(orchestrator, request_id="g-2", source=other)
            copy_folder = Path(elsewhere["cache_path"]).parent
            self.assertTrue((copy_folder / entry.file).exists())
            emit = await self._delete_answer(orchestrator, explained, entry.created_at, entry.file, "d-1")
            self.assertEqual(emit.of_type("error"), [], emit.messages)
            detailed = await self._send(orchestrator, elsewhere, task="explain_detail", request_id="d-2",
                                        source=other)
        self.assertEqual(detailed.of_type("error"), [], detailed.messages)
        stored = parse_document(Path(elsewhere["cache_path"]).read_text(encoding="utf-8"))
        self.assertEqual(stored.changed_answers, [])
        self.assertFalse((copy_folder / entry.file).exists())
        self.assertEqual(parse_document(detailed.of_type("result")[0]["document"]).changed_answers, [])

    async def test_a_full_refresh_keeps_the_answers_under_the_list(self) -> None:
        self._start_feature_branch()
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="diagram")):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            await self._list_the_changes(orchestrator, explained)
            await self._ask_about_the_change(orchestrator, explained, "Kept?", "q-1")
            refreshed = await self._explain(orchestrator, request_id="g-2", use_cache=False)
        self.assertEqual([entry.question for entry in parse_document(refreshed["document"]).changed_answers],
                         ["Kept?"])
        self.assertEqual(self._diagram_names(refreshed), ["checkout-url.mmd"])

    def _store_diagram_names(self) -> list[str]:
        return sorted(path.name for path in self._store_path().parent.glob("*.mmd"))

    async def test_the_list_and_its_answers_are_kept_in_a_store_beside_the_explanations(self) -> None:
        self._start_feature_branch()
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="diagram")):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            await self._list_the_changes(orchestrator, explained)
            await self._ask_about_the_change(orchestrator, explained, "Where?", "q-1")
        store = parse_document(self._store_path().read_text(encoding="utf-8"))
        self.assertEqual(store.changed_files, ["lisp/sample.el"])
        self.assertEqual([(entry.question, entry.file) for entry in store.changed_answers],
                         [("Where?", "checkout-url.mmd")])
        self.assertEqual(self._store_diagram_names(), ["checkout-url.mmd"])
        self.assertEqual(self._diagram_names(explained), ["checkout-url.mmd"], "the explanation has its copy")
        cache = ExplanationCache(self.state / "cache")
        self.assertNotIn(self._store_path(), cache.project_documents(str(self.project)))

    async def test_a_new_explanation_takes_the_list_from_the_store_of_its_commit(self) -> None:
        self._start_feature_branch()
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            head = self._head()
            # The branch gains a commit that the store does not know. Working the list out again would show it.
            self._commit_new_file("extra.txt")
            other = self._add_other_file("lisp/other.el")
            created = await self._explain(orchestrator, request_id="g-2", source=other, use_cache=False)
            self.assertEqual(parse_document(created["document"]).changed_files, ["extra.txt", "lisp/sample.el"])
        self.assertEqual(parse_document(explained["document"]).changed_files, ["lisp/sample.el"])
        self.assertEqual(parse_document(self._store_path(head).read_text(encoding="utf-8")).changed_files,
                         ["lisp/sample.el"])

    async def test_s_updates_the_store_and_another_explanation_takes_the_list_at_its_next_detail(self) -> None:
        self._start_feature_branch()
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            other = self._add_other_file("lisp/other.el")
            elsewhere = await self._explain(orchestrator, request_id="g-2", source=other)
            (self.project / "extra.txt").write_text("new\n", encoding="utf-8")
            _git_in(self.project, "add", "extra.txt")
            _git_in(self.project, "commit", "-q", "-m", "add extra.txt")
            listed = await self._send(orchestrator, explained, task="changed_files", request_id="c-1", content="")
            detailed = await self._send(orchestrator, elsewhere, task="explain_detail", request_id="d-1",
                                        source=other)
        self.assertEqual(listed.of_type("error"), [], listed.messages)
        self.assertEqual(detailed.of_type("error"), [], detailed.messages)
        expected = ["extra.txt", "lisp/sample.el"]
        self.assertEqual(parse_document(self._store_path().read_text(encoding="utf-8")).changed_files, expected)
        self.assertEqual(parse_document(listed.of_type("result")[0]["document"]).changed_files, expected)
        self.assertEqual(parse_document(detailed.of_type("result")[0]["document"]).changed_files, expected)

    async def test_a_later_detail_keeps_the_copied_diagram_under_its_name(self) -> None:
        self._start_feature_branch()
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="diagram")):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            await self._list_the_changes(orchestrator, explained)
            await self._ask_about_the_change(orchestrator, explained, "Once?", "q-1")
            detailed = await self._send(orchestrator, explained, task="explain_detail", request_id="d-1")
        self.assertEqual(detailed.of_type("error"), [], detailed.messages)
        result = detailed.of_type("result")[0]
        self.assertEqual(self._diagram_names(result), ["checkout-url.mmd"])
        self.assertEqual(self._store_diagram_names(), ["checkout-url.mmd"])
        self.assertEqual([(entry.question, entry.file) for entry in parse_document(result["document"]).changed_answers],
                         [("Once?", "checkout-url.mmd")])

    async def test_a_missing_store_is_made_again_with_the_answers_the_explanations_hold(self) -> None:
        self._start_feature_branch()
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="diagram")):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            await self._list_the_changes(orchestrator, explained)
            await self._ask_about_the_change(orchestrator, explained, "Kept?", "q-1")
            self._store_path().unlink()
            other = self._add_other_file("lisp/other.el")
            created = await self._explain(orchestrator, request_id="g-2", source=other)
        store = parse_document(self._store_path().read_text(encoding="utf-8"))
        self.assertEqual(store.changed_files, ["lisp/sample.el"])
        self.assertEqual([entry.question for entry in store.changed_answers], ["Kept?"])
        self.assertEqual([entry.question for entry in parse_document(created["document"]).changed_answers],
                         ["Kept?"])

    async def test_deleting_an_answer_removes_it_from_the_store_with_its_diagram(self) -> None:
        self._start_feature_branch()
        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="diagram")):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            await self._list_the_changes(orchestrator, explained)
            asked = await self._ask_about_the_change(orchestrator, explained, "Gone?", "q-1")
            entry = parse_document(asked.of_type("result")[0]["document"]).changed_answers[0]
            emit = await self._delete_answer(orchestrator, explained, entry.created_at, entry.file, "d-1")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        self.assertEqual(parse_document(self._store_path().read_text(encoding="utf-8")).changed_answers, [])
        self.assertEqual(self._store_diagram_names(), [])
        self.assertEqual(parse_document(Path(explained["cache_path"]).read_text(encoding="utf-8")).changed_answers,
                         [])

    async def test_questions_about_the_change_are_given_what_a_sibling_saved_about_its_own(self) -> None:
        # The sibling is a repository beside the project, with a saved answer at its current commit.
        sibling = self.project.parent / "shop-web"
        sibling.mkdir()
        _git_in(sibling, "init", "-q", "-b", "main")
        (sibling / "checkout.ts").write_text("export const x = 1;\n", encoding="utf-8")
        _git_in(sibling, "add", "-A")
        _git_in(sibling, "commit", "-q", "-m", "base")
        head = head_commit(str(sibling))
        assert head is not None
        saved = ChangedAnswer(title="Checkout warning", question="Why does checkout warn about the pay date?",
                              answer="It warns before finalise.", file="",
                              created_at="2026-12-01T10:00:00.000001+00:00")
        store = Document(file="Changed files", project=str(sibling), changed_files=["checkout.ts"],
                         changed_base="main", changed_answers=[saved])
        changed_store.save(ExplanationCache(self.state / "cache"), str(sibling), head, store)
        self._start_feature_branch()
        sent: list[tuple[str, str]] = []

        def record(task: str, values: dict[str, str]) -> str:
            text = build_user_prompt(task, values)
            sent.append((task, text))
            return text

        with EnvPatch(fake_env(self.state_file, self.argv_log, mode="diagram")), \
                mock.patch("engine.orchestrator.build_user_prompt", side_effect=record):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            await self._list_the_changes(orchestrator, explained)
            listed = await self._ask_about_the_change(orchestrator, explained,
                                                      "Why does checkout need the pay date?", "q-1")
            file = listed.of_type("result")[0]["diagrams"][0]["file"]
            asked = explain_message(self.project, self.source, task="diagram_question", view="view-ask",
                                    request_id="q-2", explanation_key=explained["explanation_key"],
                                    question="Who calls it?", diagram=file)
            emit = Collector()
            await orchestrator.handle_explain(asked, emit, "o")
        self.assertEqual(listed.of_type("error"), [], listed.messages)
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        for task in ("changed_question", "diagram_question"):
            prompts = [text for name, text in sent if name == task]
            self.assertTrue(prompts, task)
            self.assertIn("Other projects sit beside this one", prompts[-1])
            self.assertIn(f"shop-web, at commit {head[:12]}", prompts[-1])
            self.assertIn("It warns before finalise.", prompts[-1])


class VersionPipelineTests(PipelineCase):
    """Explanations kept under the content they explain: commits, working copies, and carrying over."""

    def _init_repo(self) -> None:
        _git_in(self.project, "init", "-q", "-b", "main")
        _git_in(self.project, "add", "-A")
        _git_in(self.project, "commit", "-q", "-m", "base")

    def _head(self) -> str:
        return subprocess.run(["git", "-C", str(self.project), "rev-parse", "HEAD"], capture_output=True,
                              text=True, check=True).stdout.strip()

    def _commit_source(self, text: str) -> None:
        self.source.write_text(text, encoding="utf-8")
        _git_in(self.project, "add", "-A")
        _git_in(self.project, "commit", "-q", "-m", "change the source")

    def _commit_other(self, name: str) -> None:
        (self.project / name).write_text("other\n", encoding="utf-8")
        _git_in(self.project, "add", "-A")
        _git_in(self.project, "commit", "-q", "-m", f"add {name}")

    def _folder(self) -> Path:
        return self.state / "cache" / project_folder(str(self.project)) / "lisp" / "sample.el"

    async def _explain(self, orchestrator, request_id: str = "v-1", **overrides) -> dict:
        emit = Collector()
        await orchestrator.handle_explain(explain_message(self.project, self.source, request_id=request_id,
                                                          **overrides), emit, "o")
        self.assertEqual(emit.of_type("error"), [], emit.messages)
        return emit.of_type("result")[0]

    async def test_the_same_content_on_another_commit_is_served_from_its_explanation(self) -> None:
        self._init_repo()
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            first = await self._explain(orchestrator)
            self._commit_other("extra.txt")
            again = await self._explain(orchestrator, request_id="v-2")
        self.assertTrue(again["cache_hit"])
        self.assertEqual(len(self._calls()), 1)
        self.assertEqual(parse_document(again["document"]).blob, parse_document(first["document"]).blob)

    async def test_a_reverted_file_is_served_from_its_earlier_explanation(self) -> None:
        self._init_repo()
        original = self.source.read_text(encoding="utf-8")
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            first = await self._explain(orchestrator)
            self._commit_source(original + "\n;; a new comment line\n")
            edited = await self._explain(orchestrator, request_id="v-2")
            self.assertFalse(edited["cache_hit"])
            self._commit_source(original)
            reverted = await self._explain(orchestrator, request_id="v-3")
        self.assertTrue(reverted["cache_hit"])
        self.assertEqual(parse_document(reverted["document"]).blob, parse_document(first["document"]).blob)
        self.assertEqual(len(self._calls()), 2, "the first explanation, and one call for the new line")

    async def test_a_committed_version_is_indexed_for_its_commit_and_for_main(self) -> None:
        self._init_repo()
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            result = await self._explain(orchestrator)
        blob = parse_document(result["document"]).blob
        index = json.loads((self.state / "cache" / project_folder(str(self.project)) / "commits" / self._head()
                            / "index.json").read_text(encoding="utf-8"))
        self.assertEqual(index["files"], {"lisp/sample.el": blob})
        self.assertEqual(blob, subprocess.run(["git", "-C", str(self.project), "rev-parse", "HEAD:./lisp/sample.el"],
                                              capture_output=True, text=True, check=True).stdout.strip())

    async def test_working_copies_are_kept_to_the_last_ten(self) -> None:
        self._init_repo()
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            await self._explain(orchestrator)
            text = self.source.read_text(encoding="utf-8")
            for number in range(WORKING_KEEP + 2):
                text += f";; working edit {number}\n"
                self.source.write_text(text, encoding="utf-8")
                await self._explain(orchestrator, request_id=f"w-{number}")
        listed = json.loads((self._folder() / ".versions.json").read_text(encoding="utf-8"))["working"]
        self.assertEqual(len(listed), WORKING_KEEP)
        versions = [path for path in self._folder().iterdir() if path.is_dir()]
        self.assertEqual(len(versions), WORKING_KEEP + 1, "the committed content and the working copies")

    async def test_a_change_inside_a_section_is_explained_in_full_not_carried(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            await self._explain(orchestrator)
            self.source.write_text(self.source.read_text(encoding="utf-8").replace("(+ a b)", "(+ a b 0)"),
                                   encoding="utf-8")
            edited = await self._explain(orchestrator, request_id="v-2")
        self.assertEqual(parse_document(edited["document"]).carried_from, "")
        self.assertEqual(len(self._calls()), 2, "the file is explained again, in full")

    async def test_a_carried_version_keeps_the_questions_on_its_unchanged_sections(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            asked = explain_message(self.project, self.source, task="follow_up", target=(1, 7),
                                    question="Still there?", view="view-v", request_id="f-1",
                                    explanation_key=explained["explanation_key"])
            emit = Collector()
            await orchestrator.handle_explain(asked, emit, "o")
            self.assertEqual(emit.of_type("error"), [], emit.messages)
            self.source.write_text(self.source.read_text(encoding="utf-8") + "\n;; appended\n", encoding="utf-8")
            later = await self._explain(orchestrator, request_id="v-2")
        doc = parse_document(later["document"])
        self.assertEqual(doc.carried_from, parse_document(explained["document"]).blob)
        self.assertEqual([entry.question for entry in doc.sections[0].followups], ["Still there?"])

    async def test_a_section_refresh_is_refused_for_content_the_explanation_was_not_made_for(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            orchestrator, _ = self._orchestrator()
            explained = await self._explain(orchestrator)
            self.source.write_text(self.source.read_text(encoding="utf-8").replace("(+ a b)", "(+ a b 0)"),
                                   encoding="utf-8")
            emit = Collector()
            await orchestrator.handle_explain(
                explain_message(self.project, self.source, task="explain_section", target=(1, 7), request_id="s-1",
                                explanation_key=explained["explanation_key"]), emit, "o")
        self.assertEqual([error["code"] for error in emit.of_type("error")], ["explanation_missing"])


if __name__ == "__main__":
    unittest.main()
