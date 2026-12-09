"""Gemini through Google's own API, with the official ``google-genai`` SDK."""

from __future__ import annotations

from typing import Any

from google import genai
from google.genai import types

from engine.api.adapters import map_error, per_call_timeout
from engine.api.route import Route
from engine.api.types import ApiError, ToolCall, ToolReply, ToolSpec, Turn, Usage


class GeminiAdapter:
    def __init__(self, route: Route, tools: list[ToolSpec], system: str, *, max_output_tokens: int,
                 timeout: float) -> None:
        self._route = route
        self._client = genai.Client(api_key=route.api_key,
                                    http_options=types.HttpOptions(timeout=int(per_call_timeout(timeout) * 1000)))
        self._config = types.GenerateContentConfig(
            system_instruction=system,
            max_output_tokens=max_output_tokens,
            tools=[types.Tool(function_declarations=[
                types.FunctionDeclaration(name=spec.name, description=spec.description,
                                          parameters_json_schema=spec.input_schema)
                for spec in tools
            ])],
            # The loop runs the tools itself, so the SDK must not call anything on its own.
            automatic_function_calling=types.AutomaticFunctionCallingConfig(disable=True),
        )
        self._contents: list[types.Content] = []

    async def start(self, user_text: str) -> Turn:
        self._contents = [types.Content(role="user", parts=[types.Part(text=user_text)])]
        return await self._send()

    async def reply(self, replies: list[ToolReply], note: str | None) -> Turn:
        parts: list[types.Part] = [
            types.Part(function_response=types.FunctionResponse(name=reply.name, response=_payload(reply)))
            for reply in replies
        ]
        if note:
            parts.append(types.Part(text=note))
        self._contents.append(types.Content(role="user", parts=parts))
        return await self._send()

    async def _send(self) -> Turn:
        try:
            response = await self._client.aio.models.generate_content(
                model=self._route.model_id,
                contents=self._contents,
                config=self._config,
            )
        except Exception as exc:
            raise map_error(exc, self._route) from exc
        candidates = response.candidates or []
        if not candidates or candidates[0].content is None:
            reason = response.prompt_feedback.block_reason if response.prompt_feedback else None
            raise ApiError("api_blocked", "Gemini returned no answer" + (f" ({reason})" if reason else ""))
        # The model's turn is kept exactly as it came. Gemini 3 needs its thought signatures sent back
        # with the function calls, and they are only in the raw content.
        self._contents.append(candidates[0].content)
        return parse_response(response)


def parse_response(response: Any) -> Turn:
    """Return the Turn for a Gemini response."""
    candidate = response.candidates[0]
    parts = candidate.content.parts or []
    text = "".join(part.text for part in parts if part.text and not getattr(part, "thought", False))
    calls: list[ToolCall] = []
    function_parts = [part for part in parts if part.function_call]
    for index, part in enumerate(function_parts):
        call = part.function_call
        # Gemini does not always give calls an id. The loop answers calls in order, by name, so a
        # generated id is enough here.
        calls.append(ToolCall(id=call.id or f"{call.name}-{index}", name=call.name,
                              input=dict(call.args or {})))
    usage = response.usage_metadata
    if usage is None:
        tokens = Usage()
    else:
        prompt = usage.prompt_token_count or 0
        total = usage.total_token_count or 0
        output = (total - prompt) if total else (usage.candidates_token_count or 0)
        tokens = Usage(input_tokens=prompt, output_tokens=max(output, 0))
    truncated = candidate.finish_reason == types.FinishReason.MAX_TOKENS
    return Turn(text=text, calls=calls, usage=tokens, truncated=truncated)


def _payload(reply: ToolReply) -> dict[str, Any]:
    return {"error": reply.content} if reply.is_error else {"result": reply.content}
