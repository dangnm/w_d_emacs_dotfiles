"""Plain types shared by the API backend: tool calls and results, one model turn, and the limits.

The adapters (engine/api/adapters) translate these to and from each provider's wire format, so the
agent loop (engine/api/loop.py) is the same for every provider.
"""

from __future__ import annotations

from dataclasses import dataclass, field
from typing import Any

# A tool call whose arguments were not valid JSON. The adapter puts the raw text under this key, and
# the loop tells the model to send the call again.
INVALID_ARGUMENTS = "__invalid_arguments__"


class ApiError(Exception):
    """A failure of the API backend. The orchestrator turns it into an engine error with the same code."""

    def __init__(self, code: str, message: str, *, retryable: bool = False,
                 details: dict[str, Any] | None = None) -> None:
        super().__init__(message)
        self.code = code
        self.message = message
        self.retryable = retryable
        self.details = details or {}


@dataclass(frozen=True)
class ToolCall:
    """A tool the model asked to run. ``id`` is the adapter's id for the call, given back with its result."""

    id: str
    name: str
    input: dict[str, Any]


@dataclass(frozen=True)
class ToolReply:
    """The result of one tool call, sent back to the model."""

    call_id: str
    name: str
    content: str
    is_error: bool = False


@dataclass(frozen=True)
class Usage:
    input_tokens: int = 0
    output_tokens: int = 0

    @property
    def total(self) -> int:
        return self.input_tokens + self.output_tokens

    def __add__(self, other: Usage) -> Usage:
        return Usage(self.input_tokens + other.input_tokens, self.output_tokens + other.output_tokens)


@dataclass(frozen=True)
class Turn:
    """One reply of the model: the text it wrote, the tool calls it made, and the tokens it used."""

    text: str
    calls: list[ToolCall] = field(default_factory=list)
    usage: Usage = Usage()
    # True when the reply stopped at the output limit rather than at the end of its answer.
    truncated: bool = False


@dataclass(frozen=True)
class ToolSpec:
    """A tool the model may call: its name, what it is for, and the JSON Schema of its arguments."""

    name: str
    description: str
    input_schema: dict[str, Any]


@dataclass(frozen=True)
class Limits:
    """Bounds on one question. Reaching one stops the question with an error, not a partial answer."""

    max_turns: int
    max_tool_calls: int
    # Input and output tokens together, over every turn. Input is sent again on each turn, so this is
    # the number that grows fast while the model reads code.
    max_tokens: int
    max_output_tokens: int


DEFAULT_LIMITS = Limits(max_turns=40, max_tool_calls=120, max_tokens=1_500_000, max_output_tokens=16_000)

# One model call may take this long before it is given up (with one retry). A whole question has its own,
# longer limit (see engine/orchestrator.py), so a stuck call ends in minutes, not in a quarter of an hour.
API_CALL_TIMEOUT_S = 120.0
