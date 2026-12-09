"""The agent loop of the API backend: ask the model, run the tools it asks for, until it submits its answer.

The model gives its answer by calling the ``submit_result`` tool, whose arguments are the task's JSON
Schema. The first call whose arguments match the schema ends the loop. A call that does not match gets
the error back, and the model may correct it. This is the same contract as the CLI's ``--json-schema``.
"""

from __future__ import annotations

from collections.abc import Callable
from dataclasses import dataclass
from typing import Any, Protocol

from jsonschema import Draft202012Validator

from engine.api.sandbox import Sandbox
from engine.api.types import INVALID_ARGUMENTS, ApiError, Limits, ToolCall, ToolReply, Turn, Usage

SUBMIT_TOOL = "submit_result"
# How many times the model may finish a reply without submitting before the question fails.
MAX_NUDGES = 2


class Adapter(Protocol):
    """One provider's conversation. The adapter keeps the history in the provider's own format."""

    async def start(self, user_text: str) -> Turn: ...

    async def reply(self, replies: list[ToolReply], note: str | None) -> Turn: ...


@dataclass(frozen=True)
class LoopResult:
    structured: dict[str, Any]
    turns: int
    tool_calls: int
    usage: Usage


def first_error(validator: Draft202012Validator, value: Any) -> str | None:
    """Return the first problem with VALUE against the schema, or None when it matches."""
    for error in validator.iter_errors(value):
        where = "/".join(str(part) for part in error.absolute_path)
        return f"{where or 'the answer'}: {error.message}"
    return None


async def run_loop(adapter: Adapter, *, schema: dict[str, Any], sandbox: Sandbox, limits: Limits,
                   user_text: str, progress: Callable[[dict[str, int]], None]) -> LoopResult:
    """Run the conversation until the model submits an answer that matches SCHEMA. Raise ApiError otherwise.

    PROGRESS is called after each round of tool calls with the characters of tool output read so far (chars),
    the model turns taken (turns) and the tool calls made (tool_calls).
    """
    validator = Draft202012Validator(schema)
    total = Usage()
    turns = 0
    tool_calls = 0
    nudges = 0
    read_chars = 0
    turn = await adapter.start(user_text)
    while True:
        turns += 1
        total = total + turn.usage
        if total.total > limits.max_tokens:
            raise ApiError("api_token_limit",
                           f"the question used more than {limits.max_tokens} tokens; ask a narrower question",
                           details={"tokens": total.total})
        if turns > limits.max_turns:
            raise ApiError("api_turn_limit", f"the question took more than {limits.max_turns} steps; "
                                             "ask a narrower question", details={"turns": turns})
        if turn.truncated and not turn.calls:
            raise ApiError("api_output_limit", "the answer was longer than the model can write in one reply")

        for call in turn.calls:
            if call.name == SUBMIT_TOOL and INVALID_ARGUMENTS not in call.input:
                problem = first_error(validator, call.input)
                if problem is None:
                    return LoopResult(structured=dict(call.input), turns=turns, tool_calls=tool_calls, usage=total)

        if turn.calls:
            replies: list[ToolReply] = []
            for call in turn.calls:
                tool_calls += 1
                if tool_calls > limits.max_tool_calls:
                    raise ApiError("api_tool_limit", f"the question used more than {limits.max_tool_calls} "
                                                     "tool calls; ask a narrower question")
                reply, chars = _answer(call, validator, sandbox)
                read_chars += chars
                replies.append(reply)
            progress({"chars": read_chars, "turns": turns, "tool_calls": tool_calls})
            turn = await adapter.reply(replies, None)
            continue

        if nudges >= MAX_NUDGES:
            raise ApiError("invalid_response", "the model finished without submitting an answer")
        nudges += 1
        turn = await adapter.reply([], f"Give your answer now by calling the {SUBMIT_TOOL} tool.")


def _answer(call: ToolCall, validator: Draft202012Validator, sandbox: Sandbox) -> tuple[ToolReply, int]:
    """Return the reply to one tool call, and the characters of output it adds."""
    if INVALID_ARGUMENTS in call.input:
        text = "error: the arguments were not valid JSON; send the call again with valid JSON"
        return ToolReply(call.id, call.name, text, is_error=True), 0
    if call.name == SUBMIT_TOOL:
        problem = first_error(validator, call.input)
        text = (f"Not accepted: {problem}. Correct the answer and call {SUBMIT_TOOL} again."
                if problem else "accepted")
        return ToolReply(call.id, call.name, text, is_error=problem is not None), 0
    text, is_error = sandbox.run(call.name, call.input)
    return ToolReply(call.id, call.name, text, is_error=is_error), len(text)
