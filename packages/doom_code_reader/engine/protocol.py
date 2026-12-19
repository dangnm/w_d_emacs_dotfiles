"""Wire-level helpers: newline-delimited JSON encoding and outgoing message builders.

The shapes produced here are documented in PROTOCOL.md. Keep them in sync.
"""

from __future__ import annotations

import json
from typing import Any

from engine.config import ENGINE_VERSION, PROTOCOL_VERSION

ERROR_CODES = (
    "bad_request",
    "claude_not_found",
    "claude_timeout",
    "claude_failed",
    "invalid_response",
    # An import file is not a code reader archive, or holds an entry that is not allowed (engine/archive.py).
    "bad_archive",
    # A follow-up or section refresh names an explanation that is no longer cached,
    # or a section that the explanation no longer has.
    "explanation_missing",
    "internal",
    # The model API backend (engine/api). Each code names one reason a question cannot be answered.
    "bad_model",
    "unknown_provider",
    "api_key_missing",
    "litellm_not_configured",
    "bad_schema",
    "api_auth_failed",
    "api_rate_limited",
    "api_unavailable",
    "api_timeout",
    "api_failed",
    "api_blocked",
    "api_token_limit",
    "api_turn_limit",
    "api_tool_limit",
    "api_output_limit",
)


class ProtocolError(Exception):
    """An inbound line is not a JSON object."""


def encode(message: dict[str, Any]) -> bytes:
    """Serialise one message as a single UTF-8 line."""
    return (json.dumps(message, ensure_ascii=False, separators=(",", ":")) + "\n").encode("utf-8")


def decode(line: bytes) -> dict[str, Any]:
    """Parse one inbound line. Raises :class:`ProtocolError` if it is not an object."""
    try:
        value = json.loads(line.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise ProtocolError(f"invalid JSON: {exc}") from exc
    if not isinstance(value, dict):
        raise ProtocolError("message must be a JSON object")
    return value


def error(request_id: str | None, code: str, message: str, *, retryable: bool = False,
          details: dict[str, Any] | None = None) -> dict[str, Any]:
    assert code in ERROR_CODES, code
    return {
        "type": "error",
        "id": request_id,
        "code": code,
        "message": message,
        "retryable": retryable,
        "details": details or {},
    }


def progress(request_id: str, phase: str, elapsed_ms: int, output_chars: int,
             steps: dict[str, int] | None = None) -> dict[str, Any]:
    message: dict[str, Any] = {
        "type": "progress",
        "id": request_id,
        "phase": phase,
        "elapsed_ms": elapsed_ms,
        "output_chars": output_chars,
    }
    # A request made of several model calls (a detail explanation) reports how many are done.
    if steps is not None:
        message["steps"] = steps
    return message


def cancelled(request_id: str, reason: str) -> dict[str, Any]:
    return {"type": "cancelled", "id": request_id, "reason": reason}


def pong(claude: dict[str, Any] | None, claude_error: str | None) -> dict[str, Any]:
    return {
        "type": "pong",
        "protocol": PROTOCOL_VERSION,
        "engine_version": ENGINE_VERSION,
        "claude": claude,
        "claude_error": claude_error,
    }
