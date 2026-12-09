"""The provider adapters of the API backend, and the one place that picks between them.

Each adapter imports its SDK only when it is used, so a reader that answers with the Claude CLI does not
need any of them installed. On a device where one provider is enough, install only that SDK:

- anthropic: ``pip install anthropic``
- openai (also used for LiteLLM): ``pip install openai``
- gemini: ``pip install google-genai``
"""

from __future__ import annotations

from typing import Any

from engine.api.route import Route
from engine.api.types import API_CALL_TIMEOUT_S, ApiError, ToolSpec

_SDK_PACKAGES = {"anthropic": "anthropic", "openai": "openai", "gemini": "google-genai"}
_MESSAGE_LIMIT = 300


def make_adapter(route: Route, tools: list[ToolSpec], system: str, *, max_output_tokens: int,
                 timeout: float, effort: str | None = None) -> Any:
    """Return the adapter for ROUTE, or raise ApiError when its SDK is not installed.

    Gemini does not take the effort setting yet, so it is not passed to it.
    """
    package = _SDK_PACKAGES[route.transport]
    try:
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
    except ImportError as exc:
        raise ApiError("api_sdk_missing",
                       f"the {package} package is not installed; install it with: pip install {package}") from exc


def map_error(exc: BaseException, route: Route) -> ApiError:
    """Turn an SDK exception into an ApiError with the same meaning, without the key in its message."""
    if isinstance(exc, ApiError):
        return exc
    name = type(exc).__name__
    status = getattr(exc, "status_code", None)
    where = "LiteLLM" if route.via == "litellm" else route.transport
    text = redact(str(exc), route.api_key)[:_MESSAGE_LIMIT]
    if status in (401, 403) or "Authentication" in name or "PermissionDenied" in name:
        return ApiError("api_auth_failed", f"{where} rejected the key (status {status})")
    if status == 429 or "RateLimit" in name:
        return ApiError("api_rate_limited", f"{where} is rate limiting requests; try again shortly", retryable=True)
    if "Timeout" in name:
        return ApiError("api_timeout", f"{where} did not answer in time", retryable=True)
    if (status is not None and status >= 500) or "Connection" in name:
        return ApiError("api_unavailable", f"{where} is unavailable ({status or name})", retryable=True)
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
