"""Pick the provider, the model and the key for a request, from its model name and the environment.

A model name with a provider in front of it selects the API backend:

- ``anthropic/claude-opus-4-6``: Anthropic's own API
- ``openai/gpt-6.1-sol``: OpenAI's own API
- ``gemini/gemini-3.1-flash-lite``: Google's own API
- ``litellm/openai/gpt-6.1-sol``: a LiteLLM proxy; the rest of the name is the name the proxy knows

A name without a slash is a Claude Code CLI model, as before.

Keys come only from the environment, and each key goes only to its own address:

- ``DOOM_CODE_READER_MODEL_KEY`` for a provider's own API
- ``LITELLM_API_KEY`` and ``LITELLM_BASE_URL`` for a LiteLLM proxy

The keys are never read from a project file, and no provider key is sent to a LiteLLM proxy or the
other way round.
"""

from __future__ import annotations

from collections.abc import Mapping
from dataclasses import dataclass, field

from engine.api.types import ApiError

MODEL_VAR = "DOOM_CODE_READER_MODEL"
MODEL_KEY_VAR = "DOOM_CODE_READER_MODEL_KEY"
LITELLM_KEY_VAR = "LITELLM_API_KEY"
LITELLM_URL_VAR = "LITELLM_BASE_URL"
# Extra folders the reader may read, separated like PATH (a colon on macOS and Android).
FOLDERS_VAR = "DOOM_CODE_READER_FOLDERS"
LITELLM = "litellm"
PROVIDERS = ("anthropic", "openai", "gemini")


@dataclass(frozen=True)
class Route:
    """Where a request goes. ``transport`` is the wire format; a LiteLLM proxy speaks the OpenAI one."""

    transport: str
    via: str  # "direct" or "litellm"
    model_id: str
    api_key: str = field(repr=False)  # never printed, even by a debugger or a log line
    base_url: str | None = None  # None for the provider's own address


def is_api_model(model: str | None) -> bool:
    """Return True when MODEL names a provider, so the API backend answers instead of the Claude CLI."""
    return bool(model) and "/" in model


def _value(env: Mapping[str, str], name: str) -> str:
    return (env.get(name) or "").strip()


def resolve(model: str, env: Mapping[str, str]) -> Route:
    """Return the route for MODEL, reading the key and address from ENV. Raise ApiError when unusable."""
    provider, _, rest = model.partition("/")
    if provider == LITELLM:
        url = _value(env, LITELLM_URL_VAR)
        key = _value(env, LITELLM_KEY_VAR)
        if not rest:
            raise ApiError("bad_model", f"the model name after litellm/ is empty in '{model}'")
        if not url:
            raise ApiError("litellm_not_configured",
                           f"set {LITELLM_URL_VAR} to the LiteLLM address (the one the company scripts use)")
        if not key:
            raise ApiError("api_key_missing", f"set {LITELLM_KEY_VAR} to the LiteLLM key")
        return Route(transport="openai", via="litellm", model_id=rest, api_key=key, base_url=url.rstrip("/"))
    if provider not in PROVIDERS:
        raise ApiError("unknown_provider",
                       f"unknown provider '{provider}' in model '{model}'; "
                       "put anthropic/, openai/, gemini/ or litellm/ in front of the model name")
    if not rest:
        raise ApiError("bad_model", f"the model name after {provider}/ is empty")
    key = _value(env, MODEL_KEY_VAR)
    if not key:
        raise ApiError("api_key_missing", f"set {MODEL_KEY_VAR} to the API key for {provider}")
    return Route(transport=provider, via="direct", model_id=rest, api_key=key, base_url=None)
