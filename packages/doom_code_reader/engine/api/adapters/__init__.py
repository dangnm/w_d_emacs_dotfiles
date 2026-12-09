"""The provider adapters of the API backend, and the one place that picks between them.

Each adapter speaks its provider's HTTP API directly (see engine/api/http.py), so the API backend needs no
provider SDK: a device with Python and the standard library is enough.
"""

from __future__ import annotations

from typing import Any

from engine.api.http import HttpError
from engine.api.route import Route
from engine.api.types import API_CALL_TIMEOUT_S, ApiError, ToolSpec

_MESSAGE_LIMIT = 300


def make_adapter(route: Route, tools: list[ToolSpec], system: str, *, max_output_tokens: int,
                 timeout: float, effort: str | None = None) -> Any:
    """Return the adapter for ROUTE.

    Gemini does not take the effort setting yet, so it is not passed to it.
    """
    if route.transport == "anthropic":
        from engine.api.adapters.anthropic_adapter import AnthropicAdapter
        return AnthropicAdapter(route, tools, system, max_output_tokens=max_output_tokens, timeout=timeout,
                                effort=effort)
    if route.transport == "openai":
        from engine.api.adapters.openai_adapter import OpenAIAdapter
        return OpenAIAdapter(route, tools, system, max_output_tokens=max_output_tokens, timeout=timeout,
                             effort=effort)
    from engine.api.adapters.gemini_adapter import GeminiAdapter
    return GeminiAdapter(route, tools, system, max_output_tokens=max_output_tokens, timeout=timeout)


def map_error(exc: BaseException, route: Route) -> ApiError:
    """Turn a failed call into an ApiError with the same meaning, without the key in its message."""
    if isinstance(exc, ApiError):
        return exc
    where = "LiteLLM" if route.via == "litellm" else route.transport
    if not isinstance(exc, HttpError):
        # Not a provider answer: report the kind of error only, so that no request data is shown.
        return ApiError("api_failed", f"{where} call failed: {type(exc).__name__}")
    status = exc.status_code
    text = redact(exc.detail, route.api_key)[:_MESSAGE_LIMIT]
    if status in (401, 403):
        return ApiError("api_auth_failed", f"{where} rejected the key (status {status})")
    if status == 429:
        return ApiError("api_rate_limited", f"{where} is rate limiting requests; try again shortly", retryable=True)
    if exc.kind == "timeout":
        return ApiError("api_timeout", f"{where} did not answer in time", retryable=True)
    if exc.kind == "connection" or (status is not None and status >= 500):
        return ApiError("api_unavailable", f"{where} is unavailable ({status or 'no connection'})", retryable=True)
    detail = f" (status {status})" if status is not None else ""
    return ApiError("api_failed", f"{where} call failed{detail}: {text}")


def redact(text: str, secret: str) -> str:
    """Return TEXT with SECRET removed, so an error message never shows a key."""
    return text.replace(secret, "[key]") if secret else text


def rejects_parameter(exc: BaseException, words: tuple[str, ...]) -> bool:
    """Return True when the provider refused a request (a 400 error) because of a parameter named in WORDS."""
    if getattr(exc, "status_code", None) != 400:
        return False
    text = str(exc).lower()
    return any(word in text for word in words)


def per_call_timeout(timeout: float) -> float:
    """Return the timeout of one model call: TIMEOUT, but never more than the limit for a single call."""
    return min(timeout, API_CALL_TIMEOUT_S)
