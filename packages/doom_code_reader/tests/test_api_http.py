"""The HTTP client of the API backend, and the Anthropic and Gemini wire formats, against a local server.

The server records each request (path, headers, JSON body) and answers with the next scripted reply. The
key goes in a header and never in the body, and a failed call says what happened without showing the key.
"""

from __future__ import annotations

import asyncio
import json
import os
import socket
import tempfile
import threading
import time
import unittest
import urllib.error
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any
from unittest import mock

from engine.api.call import run_task
from engine.api.http import HttpError, post_json
from engine.api.route import Route
from engine.api.sandbox import Sandbox
from engine.api.types import ApiError

SCHEMA: dict[str, Any] = {"type": "object", "properties": {"answer": {"type": "string"}}, "required": ["answer"]}


class _Scripted(BaseHTTPRequestHandler):
    """Answers each POST with the next (status, payload) of ``script``; a bytes payload is sent as it is."""

    script: list[tuple[int, Any]] = []
    seen: list[dict[str, Any]] = []
    delay = 0.0

    def do_POST(self) -> None:  # noqa: N802 - the name the HTTP server requires
        length = int(self.headers.get("Content-Length", "0"))
        raw = self.rfile.read(length)
        type(self).seen.append({
            "path": self.path,
            "headers": {name.lower(): value for name, value in self.headers.items()},
            "body": json.loads(raw or b"{}"),
        })
        if type(self).delay:
            time.sleep(type(self).delay)
        status, payload = type(self).script.pop(0)
        data = payload if isinstance(payload, bytes) else json.dumps(payload).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *args: Any) -> None:  # keep the test output quiet
        return


def _anthropic_submit(answer: str) -> dict[str, Any]:
    return {"id": "msg_1", "type": "message", "role": "assistant", "model": "claude-opus-4-6",
            "content": [{"type": "tool_use", "id": "toolu_submit", "name": "submit_result",
                         "input": {"answer": answer}}],
            "stop_reason": "tool_use", "stop_sequence": None,
            "usage": {"input_tokens": 5, "output_tokens": 3}}


def _gemini_submit(answer: str) -> dict[str, Any]:
    return {"candidates": [{"content": {"role": "model", "parts": [
                {"functionCall": {"name": "submit_result", "args": {"answer": answer}}}]},
                "finishReason": "STOP"}],
            "usageMetadata": {"promptTokenCount": 9, "candidatesTokenCount": 2, "totalTokenCount": 11}}


class HttpClientTests(unittest.TestCase):
    def setUp(self) -> None:
        self._servers: list[ThreadingHTTPServer] = []

    def tearDown(self) -> None:
        for server in self._servers:
            server.shutdown()
            server.server_close()

    def _serve(self, script: list[tuple[int, Any]], delay: float = 0.0) -> tuple[str, type[_Scripted]]:
        handler = type("Handler", (_Scripted,), {"script": list(script), "seen": [], "delay": delay})
        server = ThreadingHTTPServer(("127.0.0.1", 0), handler)
        self._servers.append(server)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        return f"http://127.0.0.1:{server.server_address[1]}", handler

    def test_a_json_object_reply_is_returned(self) -> None:
        url, handler = self._serve([(200, {"ok": True})])

        value = asyncio.run(post_json(f"{url}/x", {"X-Test": "1"}, {"hello": "world"}, 5))

        self.assertEqual(value, {"ok": True})
        self.assertEqual(handler.seen[0]["body"], {"hello": "world"})
        self.assertEqual(handler.seen[0]["headers"]["x-test"], "1")

    def test_an_http_error_keeps_its_status(self) -> None:
        url, _ = self._serve([(500, {"error": "boom"})])

        with self.assertRaises(HttpError) as caught:
            asyncio.run(post_json(url, {}, {}, 5))
        self.assertEqual(caught.exception.kind, "status")
        self.assertEqual(caught.exception.status_code, 500)

    def test_a_reply_that_is_not_json_is_a_protocol_error(self) -> None:
        url, _ = self._serve([(200, b"<html>not json</html>")])

        with self.assertRaises(HttpError) as caught:
            asyncio.run(post_json(url, {}, {}, 5))
        self.assertEqual(caught.exception.kind, "protocol")

    def test_a_slow_reply_is_a_timeout(self) -> None:
        url, _ = self._serve([(200, {"late": True})], delay=2.0)

        with self.assertRaises(HttpError) as caught:
            asyncio.run(post_json(url, {}, {}, 0.3))
        self.assertEqual(caught.exception.kind, "timeout")
        self.assertIn("sent no reply", caught.exception.detail)

    def test_a_refused_connection_is_a_connection_error(self) -> None:
        # Bind a port, then close it, so that nothing listens there.
        probe = socket.socket()
        probe.bind(("127.0.0.1", 0))
        port = probe.getsockname()[1]
        probe.close()

        with self.assertRaises(HttpError) as caught:
            asyncio.run(post_json(f"http://127.0.0.1:{port}", {}, {}, 5))
        self.assertEqual(caught.exception.kind, "connection")

    def test_a_host_that_does_not_accept_the_connection_says_it_could_not_connect(self) -> None:
        # urllib wraps a timeout while connecting in a URLError. A timeout after the request was sent is not wrapped.
        opener = mock.Mock()
        opener.open.side_effect = urllib.error.URLError(socket.timeout("timed out"))
        with mock.patch("engine.api.http._opener", return_value=opener):
            with self.assertRaises(HttpError) as caught:
                asyncio.run(post_json("https://proxy.example.test/v1/chat/completions", {}, {}, 7))
        self.assertEqual(caught.exception.kind, "timeout")
        self.assertIn("could not connect to proxy.example.test within 7 s", caught.exception.detail)

    def test_the_log_names_the_host_and_the_stage_but_never_the_key(self) -> None:
        url, _ = self._serve([(200, {"ok": True}), (500, {"error": "echoes sk-test-secret-123"})])

        with self.assertLogs("engine.api.http", level="INFO") as logs:
            asyncio.run(post_json(f"{url}/chat/completions", {"x-api-key": "sk-test-secret-123"}, {}, 5))
            with self.assertRaises(HttpError):
                asyncio.run(post_json(f"{url}/chat/completions", {"x-api-key": "sk-test-secret-123"}, {}, 5))

        text = "\n".join(logs.output)
        self.assertIn("127.0.0.1/chat/completions", text)
        self.assertIn("reply from 127.0.0.1/chat/completions", text)
        self.assertIn("HTTP status 500", text)
        self.assertNotIn("sk-test-secret-123", text)
        self.assertNotIn("echoes", text)

    def test_the_proxy_setting_sends_the_call_through_the_proxy(self) -> None:
        proxy, handler = self._serve([(200, {"ok": True})])

        with mock.patch.dict(os.environ, {"DOOM_CODE_READER_PROXY": proxy}):
            value = asyncio.run(post_json("http://target.example.test/v1/chat", {}, {"hello": "world"}, 5))

        self.assertEqual(value, {"ok": True})
        # A proxy receives the whole address of the target, not only its path.
        self.assertEqual(handler.seen[0]["path"], "http://target.example.test/v1/chat")
        self.assertEqual(handler.seen[0]["body"], {"hello": "world"})

    def test_without_the_setting_the_call_goes_straight_to_the_server(self) -> None:
        url, handler = self._serve([(200, {"ok": True})])

        with mock.patch.dict(os.environ, {"no_proxy": "127.0.0.1,localhost"}):
            os.environ.pop("DOOM_CODE_READER_PROXY", None)
            asyncio.run(post_json(f"{url}/v1/chat", {}, {}, 5))

        self.assertEqual(handler.seen[0]["path"], "/v1/chat")

    def test_the_log_names_the_proxy_without_any_credentials(self) -> None:
        proxy, _ = self._serve([(200, {"ok": True})])

        with mock.patch.dict(os.environ, {"DOOM_CODE_READER_PROXY": proxy}):
            with self.assertLogs("engine.api.http", level="INFO") as logs:
                asyncio.run(post_json("http://target.example.test/v1/chat", {}, {}, 5))

        self.assertIn("via proxy 127.0.0.1:", "\n".join(logs.output))

    def test_a_malformed_proxy_setting_is_refused_before_any_call(self) -> None:
        with mock.patch.dict(os.environ, {"DOOM_CODE_READER_PROXY": "socks5://proxy.example.test:1080"}):
            with self.assertRaises(HttpError) as raised:
                asyncio.run(post_json("http://target.example.test/v1/chat", {}, {}, 5))

        self.assertEqual(raised.exception.kind, "settings")
        self.assertIn("must look like http://host:port", str(raised.exception))

    def test_a_proxy_with_a_password_is_refused_and_the_password_is_never_shown(self) -> None:
        secret = "proxy-pass-123"
        setting = f"http://user:{secret}@proxy.example.test:3128"

        with mock.patch.dict(os.environ, {"DOOM_CODE_READER_PROXY": setting}):
            with self.assertLogs("engine.api.http", level="WARNING") as logs:
                with self.assertRaises(HttpError) as raised:
                    asyncio.run(post_json("http://target.example.test/v1/chat", {}, {}, 5))

        self.assertEqual(raised.exception.kind, "settings")
        self.assertNotIn(secret, str(raised.exception))
        self.assertNotIn(secret, "\n".join(logs.output))


class DirectProviderTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.root = Path(self._tmp.name).resolve()
        (self.root / "a.py").write_text("def f():\n    return 1\n", encoding="utf-8")
        self._servers: list[ThreadingHTTPServer] = []

    def tearDown(self) -> None:
        for server in self._servers:
            server.shutdown()
            server.server_close()
        self._tmp.cleanup()

    def _serve(self, script: list[tuple[int, Any]]) -> tuple[str, type[_Scripted]]:
        handler = type("Handler", (_Scripted,), {"script": list(script), "seen": [], "delay": 0.0})
        server = ThreadingHTTPServer(("127.0.0.1", 0), handler)
        self._servers.append(server)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        return f"http://127.0.0.1:{server.server_address[1]}", handler

    def _ask(self, route: Route, effort: str | None = None) -> Any:
        return asyncio.run(run_task(route=route, system="You explain code.", user="What does f return?",
                                    schema=SCHEMA, sandbox=Sandbox(self.root), timeout=30,
                                    progress=lambda info: None, effort=effort))

    def test_anthropic_is_called_with_its_own_headers_and_the_effort_setting(self) -> None:
        url, handler = self._serve([(200, _anthropic_submit("it returns 1"))])
        route = Route(transport="anthropic", via="direct", model_id="claude-opus-4-6",
                      api_key="anthropic-key", base_url=url)

        result = self._ask(route, effort="high")

        self.assertEqual(result.structured, {"answer": "it returns 1"})
        request = handler.seen[0]
        self.assertEqual(request["path"], "/v1/messages")
        self.assertEqual(request["headers"]["x-api-key"], "anthropic-key")
        self.assertEqual(request["headers"]["anthropic-version"], "2023-06-01")
        self.assertEqual(request["body"]["model"], "claude-opus-4-6")
        self.assertEqual(request["body"]["output_config"], {"effort": "high"})
        self.assertIn("submit_result", [tool["name"] for tool in request["body"]["tools"]])
        self.assertNotIn("anthropic-key", json.dumps(request["body"]))

    def test_gemini_is_called_with_its_own_key_header_and_system_instruction(self) -> None:
        url, handler = self._serve([(200, _gemini_submit("from gemini"))])
        route = Route(transport="gemini", via="direct", model_id="gemini-3.1-flash-lite",
                      api_key="gemini-key", base_url=f"{url}/v1beta")

        result = self._ask(route)

        self.assertEqual(result.structured, {"answer": "from gemini"})
        request = handler.seen[0]
        self.assertEqual(request["path"], "/v1beta/models/gemini-3.1-flash-lite:generateContent")
        self.assertEqual(request["headers"]["x-goog-api-key"], "gemini-key")
        self.assertTrue(request["body"]["systemInstruction"]["parts"][0]["text"].startswith("You explain code."))
        names = [decl["name"] for decl in request["body"]["tools"][0]["functionDeclarations"]]
        self.assertIn("submit_result", names)
        self.assertNotIn("gemini-key", json.dumps(request["body"]))

    def test_a_provider_that_rejects_the_key_is_reported_without_it(self) -> None:
        url, _ = self._serve([(401, {"type": "error", "error": {"message": "invalid key anthropic-key"}})])
        route = Route(transport="anthropic", via="direct", model_id="claude-opus-4-6",
                      api_key="anthropic-key", base_url=url)

        with self.assertRaises(ApiError) as caught:
            self._ask(route)
        self.assertEqual(caught.exception.code, "api_auth_failed")
        self.assertNotIn("anthropic-key", caught.exception.message)

    def test_a_provider_that_cannot_be_reached_is_reported_as_retryable(self) -> None:
        probe = socket.socket()
        probe.bind(("127.0.0.1", 0))
        port = probe.getsockname()[1]
        probe.close()
        route = Route(transport="gemini", via="direct", model_id="gemini-3.1-flash-lite",
                      api_key="gemini-key", base_url=f"http://127.0.0.1:{port}/v1beta")

        with self.assertRaises(ApiError) as caught:
            self._ask(route)
        self.assertEqual(caught.exception.code, "api_unavailable")
        self.assertTrue(caught.exception.retryable)
        self.assertNotIn("gemini-key", caught.exception.message)


if __name__ == "__main__":
    unittest.main()
