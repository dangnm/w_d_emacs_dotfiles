"""The provider adapters: their replies are read correctly, errors carry no key, and the LiteLLM route speaks
to a proxy the way the company scripts do (Bearer key, /chat/completions under the base address)."""

from __future__ import annotations

import asyncio
import json
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any

from engine.api.adapters import map_error, redact
from engine.api.http import HttpError
from engine.api.route import resolve
from engine.api.types import ApiError, Usage

SCHEMA: dict[str, Any] = {"type": "object", "properties": {"answer": {"type": "string"}}, "required": ["answer"]}


class _Route:
    """A stand-in for a route, for error mapping, which only needs the key and the provider."""

    via = "direct"
    transport = "openai"
    api_key = "sk-secret-value"


class AnthropicReplyTests(unittest.TestCase):
    def test_text_and_tool_calls_are_read_and_the_cache_tokens_count(self) -> None:
        from engine.api.adapters.anthropic_adapter import parse_message

        message = {
            "id": "msg_1", "type": "message", "role": "assistant", "model": "claude-opus-4-6",
            "content": [
                {"type": "text", "text": "Looking at the file."},
                {"type": "tool_use", "id": "toolu_1", "name": "Read", "input": {"file_path": "a.py"}},
            ],
            "stop_reason": "tool_use", "stop_sequence": None,
            "usage": {"input_tokens": 10, "output_tokens": 5, "cache_creation_input_tokens": 100,
                      "cache_read_input_tokens": 1000},
        }
        turn = parse_message(message)
        self.assertEqual(turn.text, "Looking at the file.")
        self.assertEqual([(call.id, call.name, call.input) for call in turn.calls],
                         [("toolu_1", "Read", {"file_path": "a.py"})])
        self.assertEqual(turn.usage, Usage(input_tokens=1110, output_tokens=5))
        self.assertFalse(turn.truncated)

    def test_a_reply_cut_at_the_output_limit_is_marked_truncated(self) -> None:
        from engine.api.adapters.anthropic_adapter import parse_message

        message = {
            "id": "msg_2", "type": "message", "role": "assistant", "model": "claude-opus-4-6",
            "content": [{"type": "text", "text": "partial"}], "stop_reason": "max_tokens", "stop_sequence": None,
            "usage": {"input_tokens": 1, "output_tokens": 1},
        }
        self.assertTrue(parse_message(message).truncated)


class OpenAIReplyTests(unittest.TestCase):
    def test_a_tool_call_is_read_and_its_arguments_are_kept_as_written_for_the_history(self) -> None:
        from engine.api.adapters.openai_adapter import parse_completion

        response = {
            "id": "c1", "object": "chat.completion", "created": 0, "model": "gpt-6.1-sol",
            "choices": [{"index": 0, "finish_reason": "tool_calls", "message": {
                "role": "assistant", "content": None,
                "tool_calls": [{"id": "call_1", "type": "function",
                                "function": {"name": "Grep", "arguments": "{\"pattern\": \"TODO\"}"}}]}}],
            "usage": {"prompt_tokens": 50, "completion_tokens": 7, "total_tokens": 57},
        }
        turn, assistant = parse_completion(response)
        self.assertEqual([(c.id, c.name, c.input) for c in turn.calls], [("call_1", "Grep", {"pattern": "TODO"})])
        self.assertEqual(turn.usage, Usage(input_tokens=50, output_tokens=7))
        self.assertEqual(assistant["tool_calls"][0]["function"]["arguments"], "{\"pattern\": \"TODO\"}")

    def test_arguments_that_are_not_json_are_marked_for_the_loop_to_report(self) -> None:
        from engine.api.adapters.openai_adapter import parse_completion
        from engine.api.types import INVALID_ARGUMENTS

        response = {
            "id": "c2", "object": "chat.completion", "created": 0, "model": "m",
            "choices": [{"index": 0, "finish_reason": "tool_calls", "message": {
                "role": "assistant", "content": None,
                "tool_calls": [{"id": "call_2", "type": "function",
                                "function": {"name": "Read", "arguments": "{not json"}}]}}],
        }
        turn, _ = parse_completion(response)
        self.assertEqual(turn.calls[0].input, {INVALID_ARGUMENTS: "{not json"})


class GeminiReplyTests(unittest.TestCase):
    def test_thoughts_are_not_text_and_function_calls_are_read(self) -> None:
        from engine.api.adapters.gemini_adapter import parse_response

        response = {
            "candidates": [{
                "content": {"role": "model", "parts": [
                    {"text": "considering the code", "thought": True},
                    {"text": "Reading the file."},
                    {"functionCall": {"name": "Read", "args": {"file_path": "a.py"}},
                     "thoughtSignature": "c2lnbmF0dXJl"},
                ]},
                "finishReason": "STOP",
            }],
            "usageMetadata": {"promptTokenCount": 40, "candidatesTokenCount": 6, "totalTokenCount": 60},
        }
        turn = parse_response(response)
        self.assertEqual(turn.text, "Reading the file.")
        self.assertEqual([(c.name, c.input) for c in turn.calls], [("Read", {"file_path": "a.py"})])
        self.assertEqual(turn.usage, Usage(input_tokens=40, output_tokens=20))
        self.assertFalse(turn.truncated)


class ErrorTests(unittest.TestCase):
    def test_a_provider_error_is_mapped_and_the_key_never_appears_in_the_message(self) -> None:
        error = map_error(HttpError("status", 429, "limit reached for sk-secret-value"), _Route())
        self.assertEqual(error.code, "api_rate_limited")
        self.assertTrue(error.retryable)

        denied = map_error(HttpError("status", 401, "bad key sk-secret-value"), _Route())
        self.assertEqual(denied.code, "api_auth_failed")
        self.assertFalse(denied.retryable)
        self.assertNotIn("sk-secret-value", denied.message)

        other = map_error(HttpError("status", 400, "bad request with sk-secret-value inside"), _Route())
        self.assertEqual(other.code, "api_failed")
        self.assertNotIn("sk-secret-value", other.message)
        self.assertIn("[key]", other.message)

    def test_a_timeout_and_a_connection_failure_can_be_retried(self) -> None:
        timeout = map_error(HttpError("timeout", None, "could not connect to example.test within 5 s"), _Route())
        self.assertEqual(timeout.code, "api_timeout")
        self.assertIn("could not connect to example.test", timeout.message)
        self.assertTrue(timeout.retryable)

        down = map_error(HttpError("connection", None, "connection refused"), _Route())
        self.assertEqual(down.code, "api_unavailable")
        self.assertTrue(down.retryable)

        server_error = map_error(HttpError("status", 503, "overloaded"), _Route())
        self.assertEqual(server_error.code, "api_unavailable")

    def test_an_error_that_is_not_a_provider_answer_names_only_its_type(self) -> None:
        error = map_error(ValueError("sk-secret-value in the text"), _Route())
        self.assertEqual(error.code, "api_failed")
        self.assertIn("ValueError", error.message)
        self.assertNotIn("sk-secret-value", error.message)

    def test_redact_removes_the_secret_and_leaves_other_text(self) -> None:
        self.assertEqual(redact("a sk-x b", "sk-x"), "a [key] b")
        self.assertEqual(redact("nothing here", ""), "nothing here")


class _ProxyHandler(BaseHTTPRequestHandler):
    """Answers POST /v1/chat/completions with the next scripted reply, and records each request."""

    script: list[dict[str, Any]] = []
    seen: list[dict[str, Any]] = []

    def do_POST(self) -> None:  # noqa: N802 - the name the HTTP server requires
        length = int(self.headers.get("Content-Length", "0"))
        body = json.loads(self.rfile.read(length) or b"{}")
        type(self).seen.append({"path": self.path, "auth": self.headers.get("Authorization"), "body": body})
        data = json.dumps(type(self).script.pop(0)).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *args: Any) -> None:  # keep the test output quiet
        return


def _completion(message: dict[str, Any], finish: str) -> dict[str, Any]:
    return {"id": "c", "object": "chat.completion", "created": 0, "model": "gpt-6.1-sol",
            "choices": [{"index": 0, "message": message, "finish_reason": finish}],
            "usage": {"prompt_tokens": 100, "completion_tokens": 10, "total_tokens": 110}}


class LiteLLMRouteTests(unittest.TestCase):
    """The LiteLLM route, end to end: the adapter talks to a local proxy over HTTP, and the loop runs a tool."""

    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.root = Path(self._tmp.name).resolve() / "project"
        self.root.mkdir()
        (self.root / "a.py").write_text("def f():\n    return 1\n", encoding="utf-8")
        handler = type("Handler", (_ProxyHandler,), {"script": [], "seen": []})
        self.handler = handler
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), handler)
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()

    def tearDown(self) -> None:
        self.server.shutdown()
        self.server.server_close()
        self._tmp.cleanup()

    def test_a_question_is_answered_through_the_proxy_with_the_gateway_key(self) -> None:
        from engine.api.call import run_task
        from engine.api.sandbox import Sandbox

        read = {"role": "assistant", "content": None, "tool_calls": [{
            "id": "call_read", "type": "function",
            "function": {"name": "Read", "arguments": json.dumps({"file_path": "a.py"})}}]}
        submit = {"role": "assistant", "content": None, "tool_calls": [{
            "id": "call_submit", "type": "function",
            "function": {"name": "submit_result", "arguments": json.dumps({"answer": "it returns 1"})}}]}
        self.handler.script.extend([_completion(read, "tool_calls"), _completion(submit, "tool_calls")])
        port = self.server.server_address[1]
        route = resolve("litellm/openai/gpt-6.1-sol", {
            "LITELLM_API_KEY": "gateway-key", "LITELLM_BASE_URL": f"http://127.0.0.1:{port}/v1"})

        result = asyncio.run(run_task(route=route, system="You explain code.", user="What does f return?",
                                      schema=SCHEMA, sandbox=Sandbox(self.root), timeout=30,
                                      progress=lambda chars: None))

        self.assertEqual(result.structured, {"answer": "it returns 1"})
        first, second = self.handler.seen
        self.assertEqual(first["path"], "/v1/chat/completions")
        self.assertEqual(first["auth"], "Bearer gateway-key")
        self.assertEqual(first["body"]["model"], "openai/gpt-6.1-sol")
        names = [tool["function"]["name"] for tool in first["body"]["tools"]]
        self.assertEqual(names, ["Read", "Grep", "Glob", "submit_result"])
        tool_messages = [m for m in second["body"]["messages"] if m["role"] == "tool"]
        self.assertEqual(tool_messages[0]["tool_call_id"], "call_read")
        self.assertIn("return 1", tool_messages[0]["content"])

    def test_gemini_through_litellm_sends_the_gateway_key_and_never_the_gemini_key(self) -> None:
        from engine.api.call import run_task
        from engine.api.sandbox import Sandbox

        submit = {"role": "assistant", "content": None, "tool_calls": [{
            "id": "call_submit", "type": "function",
            "function": {"name": "submit_result", "arguments": json.dumps({"answer": "from gemini"})}}]}
        self.handler.script.append(_completion(submit, "tool_calls"))
        port = self.server.server_address[1]
        route = resolve("litellm/gemini/gemini-3.1-flash-lite", {
            "LITELLM_API_KEY": "gateway-key", "LITELLM_BASE_URL": f"http://127.0.0.1:{port}/v1",
            "DOOM_CODE_READER_MODEL_KEY": "google-direct-key"})

        result = asyncio.run(run_task(route=route, system="You explain code.", user="Question?",
                                      schema=SCHEMA, sandbox=Sandbox(self.root), timeout=30,
                                      progress=lambda chars: None))

        self.assertEqual(result.structured, {"answer": "from gemini"})
        request = self.handler.seen[0]
        self.assertEqual(request["auth"], "Bearer gateway-key")
        self.assertEqual(request["body"]["model"], "gemini/gemini-3.1-flash-lite")
        self.assertNotIn("google-direct-key", json.dumps(request))


class _EffortProxyHandler(BaseHTTPRequestHandler):
    """Answers chat requests with a submit_result call. With REJECT set, it refuses reasoning_effort (400)."""

    script: list[dict[str, Any]] = []
    seen: list[dict[str, Any]] = []
    reject = False

    def do_POST(self) -> None:  # noqa: N802 - the name the HTTP server requires
        length = int(self.headers.get("Content-Length", "0"))
        body = json.loads(self.rfile.read(length) or b"{}")
        type(self).seen.append(body)
        if type(self).reject and "reasoning_effort" in body:
            status = 400
            payload: dict[str, Any] = {"error": {
                "message": "Unsupported parameter: reasoning_effort is not supported by this model.",
                "type": "invalid_request_error", "code": "unsupported_parameter"}}
        else:
            status = 200
            payload = type(self).script.pop(0)
        data = json.dumps(payload).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *args: Any) -> None:
        return


class ReasoningEffortTests(unittest.TestCase):
    """The effort setting of the CLI reaches the model; a model that refuses it answers without it."""

    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.root = Path(self._tmp.name).resolve()
        (self.root / "a.py").write_text("x = 1\n", encoding="utf-8")

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def _answer(self, reject: bool) -> tuple[Any, list[dict[str, Any]]]:
        from engine.api.call import run_task
        from engine.api.sandbox import Sandbox

        submit = {"role": "assistant", "content": None, "tool_calls": [{
            "id": "call_submit", "type": "function",
            "function": {"name": "submit_result", "arguments": json.dumps({"answer": "done"})}}]}
        handler = type("Handler", (_EffortProxyHandler,), {
            "script": [_completion(submit, "tool_calls")], "seen": [], "reject": reject})
        server = ThreadingHTTPServer(("127.0.0.1", 0), handler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            route = resolve("litellm/openai/gpt-6-sol", {
                "LITELLM_API_KEY": "gateway-key",
                "LITELLM_BASE_URL": f"http://127.0.0.1:{server.server_address[1]}/v1"})
            result = asyncio.run(run_task(route=route, system="You explain code.", user="Question?",
                                          schema=SCHEMA, sandbox=Sandbox(self.root), timeout=30,
                                          progress=lambda info: None, effort="high"))
        finally:
            server.shutdown()
            server.server_close()
        return result, handler.seen

    def test_the_effort_setting_is_sent_to_the_model(self) -> None:
        result, seen = self._answer(reject=False)
        self.assertEqual(result.structured, {"answer": "done"})
        self.assertEqual(seen[0]["reasoning_effort"], "high")

    def test_a_model_that_refuses_the_effort_setting_answers_without_it(self) -> None:
        result, seen = self._answer(reject=True)
        self.assertEqual(result.structured, {"answer": "done"})
        self.assertEqual(seen[0]["reasoning_effort"], "high")
        self.assertNotIn("reasoning_effort", seen[1])


if __name__ == "__main__":
    unittest.main()
