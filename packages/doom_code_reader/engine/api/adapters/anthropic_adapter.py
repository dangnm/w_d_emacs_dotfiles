"""Claude through Anthropic's own Messages API, over HTTPS (no SDK)."""

from __future__ import annotations

import logging
from typing import Any

from engine.api.adapters import map_error, per_call_timeout, rejects_parameter
from engine.api.http import HttpError, post_json
from engine.api.route import Route
from engine.api.types import INVALID_ARGUMENTS, ToolCall, ToolReply, ToolSpec, Turn, Usage

log = logging.getLogger(__name__)

DEFAULT_BASE_URL = "https://api.anthropic.com"
API_VERSION = "2023-06-01"
_CACHE = {"type": "ephemeral"}
# The effort levels the Messages API takes, as the CLI names them.
_EFFORT_LEVELS = frozenset({"low", "medium", "high", "xhigh", "max"})


class AnthropicAdapter:
    def __init__(self, route: Route, tools: list[ToolSpec], system: str, *, max_output_tokens: int,
                 timeout: float, effort: str | None = None) -> None:
        self._route = route
        self._url = f"{(route.base_url or DEFAULT_BASE_URL).rstrip('/')}/v1/messages"
        # Each call waits at most this long, and a failed call is not sent again.
        self._timeout = per_call_timeout(timeout)
        self._effort = effort if effort in _EFFORT_LEVELS else None
        self._max_output_tokens = max_output_tokens
        # The system prompt and the tool list do not change during a question, so they are cached.
        self._system = [{"type": "text", "text": system, "cache_control": _CACHE}]
        self._tools: list[dict[str, Any]] = [
            {"name": spec.name, "description": spec.description, "input_schema": spec.input_schema}
            for spec in tools
        ]
        if self._tools:
            self._tools[-1]["cache_control"] = _CACHE
        self._messages: list[dict[str, Any]] = []

    async def start(self, user_text: str) -> Turn:
        self._messages = [{"role": "user", "content": user_text}]
        return await self._send()

    async def reply(self, replies: list[ToolReply], note: str | None) -> Turn:
        blocks: list[dict[str, Any]] = []
        for reply in replies:
            block: dict[str, Any] = {"type": "tool_result", "tool_use_id": reply.call_id, "content": reply.content}
            if reply.is_error:
                block["is_error"] = True
            blocks.append(block)
        if note:
            blocks.append({"type": "text", "text": note})
        self._messages.append({"role": "user", "content": blocks})
        return await self._send()

    async def _create(self) -> dict[str, Any]:
        body: dict[str, Any] = {
            "model": self._route.model_id,
            "max_tokens": self._max_output_tokens,
            "system": self._system,
            "tools": self._tools,
            "messages": self._messages,
        }
        if self._effort:
            body["output_config"] = {"effort": self._effort}
        headers = {"x-api-key": self._route.api_key, "anthropic-version": API_VERSION}
        return await post_json(self._url, headers, body, self._timeout)

    async def _send(self) -> Turn:
        try:
            message = await self._create()
        except Exception as exc:
            if self._effort is None or not rejects_parameter(exc, ("effort", "output_config")):
                raise map_error(exc, self._route) from exc
            # The model does not take an effort setting. Answer without one from now on.
            log.warning("the model does not take output_config effort; continuing without it")
            self._effort = None
            try:
                message = await self._create()
            except Exception as again:
                raise map_error(again, self._route) from again
        # The reply goes back exactly as it came, so the history stays valid for the next turn.
        self._messages.append({"role": "assistant", "content": message.get("content") or []})
        return parse_message(message)


def parse_message(message: dict[str, Any]) -> Turn:
    """Return the Turn for an Anthropic Messages response."""
    blocks = message.get("content") or []
    text = "".join(block.get("text") or "" for block in blocks if block.get("type") == "text")
    calls = [
        ToolCall(id=str(block.get("id") or ""), name=str(block.get("name") or ""),
                 input=_arguments(block.get("input")))
        for block in blocks if block.get("type") == "tool_use"
    ]
    usage = message.get("usage") or {}
    # Tokens read from or written to the cache count too: the budget is about how much is processed.
    input_tokens = ((usage.get("input_tokens") or 0) + (usage.get("cache_creation_input_tokens") or 0)
                    + (usage.get("cache_read_input_tokens") or 0))
    return Turn(text=text, calls=calls, usage=Usage(input_tokens, usage.get("output_tokens") or 0),
                truncated=message.get("stop_reason") == "max_tokens")


def _arguments(value: Any) -> dict[str, Any]:
    return value if isinstance(value, dict) else {INVALID_ARGUMENTS: str(value)}
