"""Gemini through Google's own Generative Language API, over HTTPS (no SDK)."""

from __future__ import annotations

from typing import Any

from engine.api.adapters import map_error, per_call_timeout
from engine.api.http import post_json
from engine.api.route import Route
from engine.api.types import ApiError, ToolCall, ToolReply, ToolSpec, Turn, Usage

DEFAULT_BASE_URL = "https://generativelanguage.googleapis.com/v1beta"


class GeminiAdapter:
    def __init__(self, route: Route, tools: list[ToolSpec], system: str, *, max_output_tokens: int,
                 timeout: float) -> None:
        self._route = route
        self._url = f"{(route.base_url or DEFAULT_BASE_URL).rstrip('/')}/models/{route.model_id}:generateContent"
        self._timeout = per_call_timeout(timeout)
        self._system: dict[str, Any] = {"parts": [{"text": system}]}
        self._max_output_tokens = max_output_tokens
        # The loop runs the tools itself: the API is only asked for function calls, never runs them.
        self._tools: list[dict[str, Any]] = []
        if tools:
            self._tools = [{"functionDeclarations": [
                {"name": spec.name, "description": spec.description, "parametersJsonSchema": spec.input_schema}
                for spec in tools
            ]}]
        self._contents: list[dict[str, Any]] = []

    async def start(self, user_text: str) -> Turn:
        self._contents = [{"role": "user", "parts": [{"text": user_text}]}]
        return await self._send()

    async def reply(self, replies: list[ToolReply], note: str | None) -> Turn:
        parts: list[dict[str, Any]] = [
            {"functionResponse": {"name": reply.name, "response": _payload(reply)}} for reply in replies
        ]
        if note:
            parts.append({"text": note})
        self._contents.append({"role": "user", "parts": parts})
        return await self._send()

    async def _send(self) -> Turn:
        body: dict[str, Any] = {
            "systemInstruction": self._system,
            "contents": self._contents,
            "generationConfig": {"maxOutputTokens": self._max_output_tokens},
        }
        if self._tools:
            body["tools"] = self._tools
        try:
            response = await post_json(self._url, {"x-goog-api-key": self._route.api_key}, body, self._timeout)
        except Exception as exc:
            raise map_error(exc, self._route) from exc
        candidates = response.get("candidates") or []
        content = candidates[0].get("content") if candidates else None
        if not content:
            reason = (response.get("promptFeedback") or {}).get("blockReason")
            raise ApiError("api_blocked", "Gemini returned no answer" + (f" ({reason})" if reason else ""))
        # The model's turn is kept exactly as it came. Gemini 3 needs its thought signatures sent back
        # with the function calls, and they are only in the raw content.
        self._contents.append(content)
        return parse_response(response)


def parse_response(response: dict[str, Any]) -> Turn:
    """Return the Turn for a Gemini response."""
    candidate = (response.get("candidates") or [{}])[0]
    parts = (candidate.get("content") or {}).get("parts") or []
    text = "".join(part.get("text") or "" for part in parts if "text" in part and not part.get("thought"))
    calls: list[ToolCall] = []
    function_parts = [part["functionCall"] for part in parts if "functionCall" in part]
    for index, call in enumerate(function_parts):
        # Gemini does not always give calls an id. The loop answers calls in order, by name, so a
        # generated id is enough here.
        calls.append(ToolCall(id=str(call.get("id") or f"{call.get('name')}-{index}"),
                              name=str(call.get("name") or ""), input=dict(call.get("args") or {})))
    usage = response.get("usageMetadata")
    if not usage:
        tokens = Usage()
    else:
        prompt = usage.get("promptTokenCount") or 0
        total = usage.get("totalTokenCount") or 0
        output = (total - prompt) if total else (usage.get("candidatesTokenCount") or 0)
        tokens = Usage(input_tokens=prompt, output_tokens=max(output, 0))
    truncated = candidate.get("finishReason") == "MAX_TOKENS"
    return Turn(text=text, calls=calls, usage=tokens, truncated=truncated)


def _payload(reply: ToolReply) -> dict[str, Any]:
    return {"error": reply.content} if reply.is_error else {"result": reply.content}
