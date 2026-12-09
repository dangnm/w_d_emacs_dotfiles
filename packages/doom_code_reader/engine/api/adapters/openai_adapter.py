"""OpenAI's Chat Completions API, over HTTPS (no SDK).

A LiteLLM proxy speaks the same API, so it uses this adapter too, with its own address and key.
"""

from __future__ import annotations

import json
import logging
from typing import Any

from engine.api.adapters import map_error, per_call_timeout, rejects_parameter
from engine.api.http import HttpError, post_json
from engine.api.route import Route
from engine.api.types import INVALID_ARGUMENTS, ToolCall, ToolReply, ToolSpec, Turn, Usage

log = logging.getLogger(__name__)

DEFAULT_BASE_URL = "https://api.openai.com/v1"
# The reasoning effort levels that Chat Completions takes. The levels above high are sent as high.
_REASONING_EFFORT = {"low": "low", "medium": "medium", "high": "high", "xhigh": "high", "max": "high"}


class OpenAIAdapter:
    def __init__(self, route: Route, tools: list[ToolSpec], system: str, *, max_output_tokens: int,
                 timeout: float, effort: str | None = None) -> None:
        self._route = route
        self._url = f"{(route.base_url or DEFAULT_BASE_URL).rstrip('/')}/chat/completions"
        self._timeout = per_call_timeout(timeout)
        self._max_output_tokens = max_output_tokens
        self._effort = _REASONING_EFFORT.get(effort or "")
        self._tools: list[dict[str, Any]] = [
            {"type": "function",
             "function": {"name": spec.name, "description": spec.description, "parameters": spec.input_schema}}
            for spec in tools
        ]
        self._messages: list[dict[str, Any]] = [{"role": "system", "content": system}]

    async def start(self, user_text: str) -> Turn:
        self._messages.append({"role": "user", "content": user_text})
        return await self._send()

    async def reply(self, replies: list[ToolReply], note: str | None) -> Turn:
        for reply in replies:
            self._messages.append({"role": "tool", "tool_call_id": reply.call_id, "content": reply.content})
        if note:
            self._messages.append({"role": "user", "content": note})
        return await self._send()

    async def _send(self) -> Turn:
        try:
            response = await self._create()
        except Exception as exc:
            if self._effort is None or not rejects_parameter(exc, ("reasoning", "effort")):
                raise map_error(exc, self._route) from exc
            # The model does not take a reasoning effort. Answer without one from now on.
            log.warning("the model does not take reasoning_effort; continuing without it")
            self._effort = None
            try:
                response = await self._create()
            except Exception as again:
                raise map_error(again, self._route) from again
        turn, assistant = parse_completion(response)
        self._messages.append(assistant)
        return turn

    async def _create(self) -> dict[str, Any]:
        body: dict[str, Any] = {
            "model": self._route.model_id,
            "messages": self._messages,
            "max_completion_tokens": self._max_output_tokens,
        }
        if self._tools:
            body["tools"] = self._tools
        if self._effort:
            body["reasoning_effort"] = self._effort
        return await post_json(self._url, {"Authorization": f"Bearer {self._route.api_key}"}, body, self._timeout)


def parse_completion(response: dict[str, Any]) -> tuple[Turn, dict[str, Any]]:
    """Return the Turn for a Chat Completions response, and the assistant message to keep in the history."""
    choice = (response.get("choices") or [{}])[0]
    message = choice.get("message") or {}
    calls: list[ToolCall] = []
    echoed: list[dict[str, Any]] = []
    for call in message.get("tool_calls") or []:
        function = call.get("function") or {}
        raw = function.get("arguments") or ""
        calls.append(ToolCall(id=str(call.get("id") or ""), name=str(function.get("name") or ""),
                              input=_parse_arguments(raw)))
        # The arguments go back as the model wrote them, not as they were parsed.
        echoed.append({"id": call.get("id"), "type": "function",
                       "function": {"name": function.get("name"), "arguments": raw}})
    assistant: dict[str, Any] = {"role": "assistant", "content": message.get("content")}
    if echoed:
        assistant["tool_calls"] = echoed
    usage = response.get("usage") or {}
    tokens = Usage(input_tokens=usage.get("prompt_tokens") or 0, output_tokens=usage.get("completion_tokens") or 0)
    turn = Turn(text=message.get("content") or "", calls=calls, usage=tokens,
                truncated=choice.get("finish_reason") == "length")
    return turn, assistant


def _parse_arguments(raw: str) -> dict[str, Any]:
    if not raw.strip():
        return {}
    try:
        value = json.loads(raw)
    except ValueError:
        return {INVALID_ARGUMENTS: raw}
    return value if isinstance(value, dict) else {INVALID_ARGUMENTS: raw}
