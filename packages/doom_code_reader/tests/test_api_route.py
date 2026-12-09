"""Which provider, model and key a request uses, and that no key leaks to the wrong address."""

from __future__ import annotations

import unittest

from engine.api.route import is_api_model, resolve
from engine.api.types import ApiError

DIRECT_ENV = {"DOOM_CODE_READER_MODEL_KEY": "  direct-key  "}
LITELLM_ENV = {"LITELLM_API_KEY": "gateway-key", "LITELLM_BASE_URL": "https://gateway.example/v1/"}


class RouteTests(unittest.TestCase):
    def test_a_name_without_a_slash_is_a_claude_cli_model(self) -> None:
        self.assertFalse(is_api_model(None))
        self.assertFalse(is_api_model(""))
        self.assertFalse(is_api_model("claude-opus-4-6"))
        self.assertTrue(is_api_model("anthropic/claude-opus-4-6"))

    def test_a_provider_name_selects_that_provider_with_the_direct_key(self) -> None:
        route = resolve("anthropic/claude-opus-4-6", DIRECT_ENV)
        self.assertEqual((route.transport, route.via, route.model_id), ("anthropic", "direct", "claude-opus-4-6"))
        self.assertEqual(route.api_key, "direct-key")
        self.assertIsNone(route.base_url)

    def test_gemini_and_openai_names_keep_the_model_name_as_written(self) -> None:
        self.assertEqual(resolve("gemini/gemini-3.1-flash-lite", DIRECT_ENV).model_id, "gemini-3.1-flash-lite")
        route = resolve("openai/gpt-6.1-sol", DIRECT_ENV)
        self.assertEqual((route.transport, route.model_id), ("openai", "gpt-6.1-sol"))

    def test_litellm_uses_its_own_key_and_address_and_sends_the_rest_of_the_name(self) -> None:
        route = resolve("litellm/openai/gpt-6.1-sol", LITELLM_ENV)
        self.assertEqual((route.transport, route.via), ("openai", "litellm"))
        self.assertEqual(route.model_id, "openai/gpt-6.1-sol")
        self.assertEqual(route.api_key, "gateway-key")
        self.assertEqual(route.base_url, "https://gateway.example/v1")

    def test_gemini_can_go_through_litellm_with_the_gateway_key(self) -> None:
        both = {**DIRECT_ENV, **LITELLM_ENV}
        via_gateway = resolve("litellm/gemini/gemini-3.1-flash-lite", both)
        self.assertEqual((via_gateway.transport, via_gateway.via), ("openai", "litellm"))
        self.assertEqual(via_gateway.model_id, "gemini/gemini-3.1-flash-lite")
        self.assertEqual(via_gateway.api_key, "gateway-key")
        direct = resolve("gemini/gemini-3.1-flash-lite", both)
        self.assertEqual((direct.transport, direct.via, direct.api_key), ("gemini", "direct", "direct-key"))

    def test_the_provider_key_is_never_sent_to_litellm_and_the_litellm_key_never_to_a_provider(self) -> None:
        both = {**DIRECT_ENV, **LITELLM_ENV}
        self.assertEqual(resolve("litellm/anthropic/claude-opus-4-6", both).api_key, "gateway-key")
        self.assertEqual(resolve("anthropic/claude-opus-4-6", both).api_key, "direct-key")
        only_litellm = resolve("litellm/x/y", LITELLM_ENV)
        self.assertNotEqual(only_litellm.api_key, "direct-key")

    def test_a_missing_key_names_the_variable_and_no_value(self) -> None:
        with self.assertRaises(ApiError) as caught:
            resolve("gemini/gemini-3.1-flash-lite", {})
        self.assertEqual(caught.exception.code, "api_key_missing")
        self.assertIn("DOOM_CODE_READER_MODEL_KEY", caught.exception.message)
        with self.assertRaises(ApiError) as caught:
            resolve("litellm/openai/gpt-6.1-sol", {"LITELLM_BASE_URL": "https://gateway.example/v1"})
        self.assertIn("LITELLM_API_KEY", caught.exception.message)

    def test_litellm_needs_its_address(self) -> None:
        with self.assertRaises(ApiError) as caught:
            resolve("litellm/openai/gpt-6.1-sol", {"LITELLM_API_KEY": "gateway-key"})
        self.assertEqual(caught.exception.code, "litellm_not_configured")

    def test_an_unknown_provider_is_refused(self) -> None:
        with self.assertRaises(ApiError) as caught:
            resolve("mistral/large", DIRECT_ENV)
        self.assertEqual(caught.exception.code, "unknown_provider")

    def test_an_empty_model_name_after_the_provider_is_refused(self) -> None:
        with self.assertRaises(ApiError) as caught:
            resolve("openai/", DIRECT_ENV)
        self.assertEqual(caught.exception.code, "bad_model")

    def test_a_request_accepts_the_model_names_it_can_use_and_refuses_malformed_ones(self) -> None:
        from engine.models.request import _MODEL_RE

        for good in ["claude-opus-4-6", "claude-opus-4-6[1m]", "anthropic/claude-opus-4-6",
                     "gemini/gemini-3.1-flash-lite", "litellm/openai/gpt-6.1-sol"]:
            self.assertIsNotNone(_MODEL_RE.match(good), good)
        for bad in ["/claude", "anthropic/", "a//b", "a b", "a/b/c/d", "x" * 200, "../etc/passwd"]:
            self.assertIsNone(_MODEL_RE.match(bad), bad)

    def test_every_error_code_the_engine_can_raise_is_one_the_protocol_knows(self) -> None:
        # protocol.error() asserts that a code is in ERROR_CODES, so an unlisted code would crash a request.
        import re
        from pathlib import Path

        from engine.protocol import ERROR_CODES

        engine = Path(__file__).resolve().parent.parent / "engine"
        sources = [*engine.rglob("*.py")]
        raised = set()
        for source in sources:
            text = source.read_text(encoding="utf-8")
            raised.update(re.findall(r'(?:ApiError|EngineError)\(\s*"([a-z_]+)"', text))
        self.assertIn("api_token_limit", raised)  # the scan does find the codes
        self.assertEqual(sorted(raised - set(ERROR_CODES)), [])

    def test_the_key_is_not_shown_when_a_route_is_printed(self) -> None:
        route = resolve("openai/gpt-6.1-sol", DIRECT_ENV)
        self.assertNotIn("direct-key", repr(route))


if __name__ == "__main__":
    unittest.main()
