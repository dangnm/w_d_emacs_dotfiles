"""OpenAI's Chat Completions API, with the official ``openai`` SDK.

A LiteLLM proxy speaks the same API, so it uses this adapter too, with its own address and key.
"""

from __future__ import annotations

import json
from typing import Any

from openai import AsyncOpenAI

from engine.api.adapters import map_error
from engine.api.route import Route
from engine.api.types import INVALID_ARGUMENTS, ToolCall, ToolReply, ToolSpec, Turn, Usage


class OpenAIAdapter:
    def __init__(self, route: Route, tools: list[ToolSpec], system: str, *, max_output_tokens: int,
                 timeout: float) -> None:
        self._route = route
        self._client = AsyncOpenAI(api_key=route.api_key, base_url=route.base_url, timeout=timeout, max_retries=2)
        self._max_output_tokens = max_output_tokens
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
            response = await self._client.chat.completions.create(
                model=self._route.model_id,
                messages=self._messages,
                tools=self._tools,
                max_completion_tokens=self._max_output_tokens,
            )
        except Exception as exc:
            raise map_error(exc, self._route) from exc
        turn, assistant = parse_completion(response)
        self._messages.append(assistant)
        return turn


def parse_completion(response: Any) -> tuple[Turn, dict[str, Any]]:
    """Return the Turn for a Chat Completions response, and the assistant message to keep in the history."""
    choice = response.choices[0]
    message = choice.message
    calls: list[ToolCall] = []
    echoed: list[dict[str, Any]] = []
    for call in message.tool_calls or []:
        raw = call.function.arguments or ""
        arguments = _parse_arguments(raw)
        calls.append(ToolCall(id=call.id, name=call.function.name, input=arguments))
        # The arguments go back as the model wrote them, not as they were parsed.
        echoed.append({"id": call.id, "type": "function",
                       "function": {"name": call.function.name, "arguments": raw}})
    assistant: dict[str, Any] = {"role": "assistant", "content": message.content}
    if echoed:
        assistant["tool_calls"] = echoed
    usage = response.usage
    tokens = Usage(input_tokens=(usage.prompt_tokens or 0) if usage else 0,
                   output_tokens=(usage.completion_tokens or 0) if usage else 0)
    turn = Turn(text=message.content or "", calls=calls, usage=tokens, truncated=choice.finish_reason == "length")
    return turn, assistant


def _parse_arguments(raw: str) -> dict[str, Any]:
    if not raw.strip():
        return {}
    try:
        value = json.loads(raw)
    except ValueError:
        return {INVALID_ARGUMENTS: raw}
    return value if isinstance(value, dict) else {INVALID_ARGUMENTS: raw}
