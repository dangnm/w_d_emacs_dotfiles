"""The orchestrator's side of the API backend: which model a request uses, when the Claude CLI is needed,
which folders are readable, what a question carries, and the structured answer through a proxy."""

from __future__ import annotations

import asyncio
import importlib.util
import json
import os
import tempfile
import threading
import unittest
from http.server import ThreadingHTTPServer
from pathlib import Path
from typing import Any

from engine.cache import ExplanationCache
from engine.claude.session import SessionStore
from engine.models.request import parse_explain
from engine.models.schema import FOLLOW_UP_SCHEMA
from engine.orchestrator import EngineError, Orchestrator, _CallResult, _reading_folders
from engine.requests import RequestRegistry
from tests.helpers import EnvPatch, explain_message, make_config, make_project
from tests.test_api_adapters import _completion, _ProxyHandler

HAVE_API = all(importlib.util.find_spec(name) is not None for name in ("openai", "jsonschema"))
SAVED_KEY = "a" * 64


class ApiOrchestratorTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        base = Path(self._tmp.name).resolve()
        self.state = base / "state"
        self.state.mkdir()
        self.work = base / "work"
        self.project = self.work / "project"
        self.project.mkdir(parents=True)
        self.source = make_project(self.project)
        self.orchestrator = Orchestrator(make_config(self.state), SessionStore(self.state / "sessions.json"),
                                         ExplanationCache(self.state / "cache"), RequestRegistry())

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def request(self, **overrides: Any):
        return parse_explain(explain_message(self.project, self.source, **overrides))

    def test_the_model_comes_from_the_request_then_the_environment(self) -> None:
        with EnvPatch({"DOOM_CODE_READER_MODEL": "gemini/gemini-3.1-flash-lite"}):
            self.assertEqual(self.orchestrator._model_for(self.request()), "gemini/gemini-3.1-flash-lite")
            self.assertEqual(self.orchestrator._model_for(self.request(model="openai/gpt-6.1-sol")),
                             "openai/gpt-6.1-sol")
        with EnvPatch({"DOOM_CODE_READER_MODEL": ""}):
            self.assertIsNone(self.orchestrator._model_for(self.request()))

    def test_a_model_with_a_provider_needs_no_claude_cli(self) -> None:
        self.assertIsNone(self.orchestrator._claude_path("anthropic/claude-opus-4-6"))
        self.assertIsNotNone(self.orchestrator._claude_path("claude-opus-4-6"))

    def test_the_folder_beside_the_project_and_the_listed_folders_are_readable(self) -> None:
        extra = self.state / "extra"
        extra.mkdir()
        with EnvPatch({"DOOM_CODE_READER_FOLDERS": os.pathsep.join([str(extra), str(self.state / "missing")])}):
            folders = _reading_folders(self.project)
        self.assertIn(self.work.resolve(), folders)
        self.assertIn(extra.resolve(), folders)
        self.assertNotIn((self.state / "missing").resolve(), folders)

    def test_a_question_carries_the_saved_explanation_because_the_api_has_no_session(self) -> None:
        self.orchestrator._load = lambda req, key: (Path("/unused"), "SAVED EXPLANATION TEXT", None)  # type: ignore[method-assign]
        question = self.request(task="follow_up", question="why?", explanation_key=SAVED_KEY)
        prompt = self.orchestrator._with_saved_explanation(question, "THE QUESTION PROMPT")
        self.assertIn("SAVED EXPLANATION TEXT", prompt)
        self.assertTrue(prompt.endswith("THE QUESTION PROMPT"))
        explanation = self.request(task="explain_file")
        self.assertEqual(self.orchestrator._with_saved_explanation(explanation, "PROMPT"), "PROMPT")

    def test_a_provider_without_its_key_is_an_engine_error_that_names_the_variable(self) -> None:
        with EnvPatch({"DOOM_CODE_READER_MODEL_KEY": ""}):
            with self.assertRaises(EngineError) as caught:
                asyncio.run(self.orchestrator._call_model(
                    self.request(), "system", "user", "gemini/gemini-3.1-flash-lite", None,
                    lambda state: None, schema=FOLLOW_UP_SCHEMA))
        self.assertEqual(caught.exception.code, "api_key_missing")
        self.assertIn("DOOM_CODE_READER_MODEL_KEY", caught.exception.message)


@unittest.skipUnless(HAVE_API, "openai or jsonschema is not installed")
class ApiOrchestratorProxyTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        base = Path(self._tmp.name).resolve()
        self.state = base / "state"
        self.state.mkdir()
        self.project = base / "project"
        self.project.mkdir()
        self.source = make_project(self.project)
        self.orchestrator = Orchestrator(make_config(self.state), SessionStore(self.state / "sessions.json"),
                                         ExplanationCache(self.state / "cache"), RequestRegistry())
        handler = type("Handler", (_ProxyHandler,), {"script": [], "seen": []})
        self.handler = handler
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), handler)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def tearDown(self) -> None:
        self.server.shutdown()
        self.server.server_close()
        self._tmp.cleanup()

    def test_a_litellm_model_answers_a_question_with_the_structured_answer(self) -> None:
        submit = {"role": "assistant", "content": None, "tool_calls": [{
            "id": "call_submit", "type": "function",
            "function": {"name": "submit_result",
                         "arguments": json.dumps({"answer": "Because it is saved.", "diagrams": []})}}]}
        self.handler.script.append(_completion(submit, "tool_calls"))
        port = self.server.server_address[1]
        req = parse_explain(explain_message(self.project, self.source, task="follow_up", question="why?",
                                            explanation_key=SAVED_KEY))
        env = {"LITELLM_API_KEY": "gateway-key", "LITELLM_BASE_URL": f"http://127.0.0.1:{port}/v1",
               "DOOM_CODE_READER_MODEL_KEY": ""}
        with EnvPatch(env):
            result = asyncio.run(self.orchestrator._call_model(
                req, "system", "user", "litellm/openai/gpt-6.1-sol", None,
                lambda state: None, schema=FOLLOW_UP_SCHEMA))
        self.assertIsInstance(result, _CallResult)
        self.assertEqual(result.structured, {"answer": "Because it is saved.", "diagrams": []})
        self.assertIsNone(result.session_id)
        self.assertEqual(self.handler.seen[0]["auth"], "Bearer gateway-key")


if __name__ == "__main__":
    unittest.main()
