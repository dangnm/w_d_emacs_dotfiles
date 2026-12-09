"""A whole explanation and a follow-up question, through the API backend, against a local LiteLLM-style proxy.

The proxy answers with the same structured answers the fake Claude CLI gives, as the submit_result tool call.
So the engine's normalising, caching and question handling run exactly as they do for the CLI.
"""

from __future__ import annotations

import importlib.util
import json
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any, Callable

from engine.cache import ExplanationCache
from engine.claude.session import SessionStore
from engine.orchestrator import Orchestrator
from engine.requests import RequestRegistry
from tests.helpers import Collector, EnvPatch, explain_message, make_config, make_project

FAKE_CLAUDE_SOURCE = Path(__file__).resolve().parent / "fixtures" / "fake_claude.py"
GATEWAY_KEY = "gateway-test-key"


def _load_fake_claude() -> Any:
    spec = importlib.util.spec_from_file_location("fake_claude_for_api_tests", FAKE_CLAUDE_SOURCE)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class _AnswerHandler(BaseHTTPRequestHandler):
    """Answers each chat request with a submit_result call holding ANSWER(prompt)."""

    answer: Callable[[str], dict[str, Any]] = staticmethod(lambda prompt: {})  # type: ignore[assignment]
    seen: list[dict[str, Any]] = []

    def do_POST(self) -> None:  # noqa: N802 - the name the HTTP server requires
        length = int(self.headers.get("Content-Length", "0"))
        body = json.loads(self.rfile.read(length) or b"{}")
        type(self).seen.append({"auth": self.headers.get("Authorization"), "body": body})
        prompt = next(m["content"] for m in reversed(body["messages"]) if m["role"] == "user")
        arguments = json.dumps(type(self).answer(prompt))
        reply = {"id": "c", "object": "chat.completion", "created": 0, "model": body["model"],
                 "choices": [{"index": 0, "finish_reason": "tool_calls", "message": {
                     "role": "assistant", "content": None, "tool_calls": [{
                         "id": f"call_{len(type(self).seen)}", "type": "function",
                         "function": {"name": "submit_result", "arguments": arguments}}]}}],
                 "usage": {"prompt_tokens": 500, "completion_tokens": 50, "total_tokens": 550}}
        data = json.dumps(reply).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *args: Any) -> None:
        return


@unittest.skipUnless(importlib.util.find_spec("openai") and importlib.util.find_spec("jsonschema"),
                     "openai or jsonschema is not installed")
class ApiPipelineTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        base = Path(self._tmp.name).resolve()
        self.state = base / "state"
        self.state.mkdir()
        self.project = base / "project"
        self.project.mkdir()
        self.source = make_project(self.project)
        fake = _load_fake_claude()
        handler = type("Handler", (_AnswerHandler,), {"answer": staticmethod(lambda p: fake._structured(p, "ok")),
                                                      "seen": []})
        self.handler = handler
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), handler)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.env = {"LITELLM_API_KEY": GATEWAY_KEY,
                    "LITELLM_BASE_URL": f"http://127.0.0.1:{self.server.server_address[1]}/v1",
                    "DOOM_CODE_READER_MODEL_KEY": ""}
        self.orchestrator = Orchestrator(make_config(self.state), SessionStore(self.state / "sessions.json"),
                                         ExplanationCache(self.state / "cache"), RequestRegistry())

    async def asyncTearDown(self) -> None:
        self.server.shutdown()
        self.server.server_close()
        self._tmp.cleanup()

    async def test_an_explanation_then_a_question_run_through_the_proxy_and_the_question_sees_the_explanation(
            self) -> None:
        model = "litellm/openai/gpt-6.1-sol"
        with EnvPatch(self.env):
            accepted = self.orchestrator.accept_explain(
                explain_message(self.project, self.source, model=model), "owner")
            emit = Collector()
            await self.orchestrator.run_explain(accepted, emit)
            explained = emit.of_type("result")
            self.assertEqual(len(explained), 1, emit.messages)
            self.assertFalse(explained[0]["cache_hit"])
            self.assertIn("giải thích giả lập", explained[0]["document"])
            key = explained[0]["explanation_key"]

            first = self.handler.seen[0]
            self.assertEqual(first["auth"], f"Bearer {GATEWAY_KEY}")
            self.assertEqual(first["body"]["model"], "openai/gpt-6.1-sol")
            self.assertEqual([t["function"]["name"] for t in first["body"]["tools"]],
                             ["Read", "Grep", "Glob", "submit_result"])

            # The same content again is served from the saved explanation, without asking the model.
            calls_before = len(self.handler.seen)
            again = Collector()
            await self.orchestrator.run_explain(self.orchestrator.accept_explain(
                explain_message(self.project, self.source, request_id="r-2", model=model), "owner"), again)
            self.assertTrue(again.of_type("result")[0]["cache_hit"])
            self.assertEqual(len(self.handler.seen), calls_before)

            # A question is asked about a section of the explanation, so it targets that section's lines.
            section = explained[0]["sections"][0]
            question = self.orchestrator.accept_explain(explain_message(
                self.project, self.source, request_id="q-1", model=model, task="follow_up",
                target=(section["source_start"], section["source_end"]),
                question="Why is this here?", explanation_key=key), "owner")
            asked = Collector()
            await self.orchestrator.run_explain(question, asked)
            answers = asked.of_type("result")
            self.assertEqual(len(answers), 1, asked.messages)
            self.assertIn("câu trả lời giả lập", json.dumps(answers[0], ensure_ascii=False))

        follow_up_prompt = next(m["content"] for m in reversed(self.handler.seen[-1]["body"]["messages"])
                                if m["role"] == "user")
        self.assertIn("<explanation>", follow_up_prompt)
        self.assertIn("giải thích giả lập", follow_up_prompt)
        self.assertIn("Why is this here?", follow_up_prompt)


if __name__ == "__main__":
    unittest.main()
