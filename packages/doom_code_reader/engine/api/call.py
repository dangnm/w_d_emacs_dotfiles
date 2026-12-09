"""Run one task through the API backend: the prompt, the tools, the limits, and the loop.

This is what the orchestrator calls in place of the Claude CLI. It returns the same structured answer
the CLI returns, so everything above it is unchanged.
"""

from __future__ import annotations

import asyncio
import logging
from collections.abc import Callable
from typing import Any

from engine.api.adapters import make_adapter
from engine.api.loop import SUBMIT_TOOL, LoopResult, run_loop
from engine.api.route import Route
from engine.api.sandbox import TOOL_SPECS, Sandbox
from engine.api.types import DEFAULT_LIMITS, ApiError, Limits, ToolSpec

log = logging.getLogger(__name__)

SUBMIT_DESCRIPTION = ("Give your final answer. Call this once, with the fields the schema asks for. "
                      "Do not write the answer as plain text.")

# Added to the system prompt for the API backend. The CLI gives its answer in its own output format,
# so the instruction to submit is needed only here.
API_INSTRUCTIONS = (
    "\n\nYou can read and search the project with the Read, Grep and Glob tools. Search for what the answer "
    "depends on: where a name is defined, where it is used, and the files involved. Follow the references "
    "across files until you can answer. When you have enough, give the answer by calling the "
    f"{SUBMIT_TOOL} tool once, with the fields it asks for. Do not write the answer as plain text."
)


async def run_task(*, route: Route, system: str, user: str, schema: dict[str, Any], sandbox: Sandbox,
                   timeout: float, progress: Callable[[dict[str, int]], None],
                   limits: Limits = DEFAULT_LIMITS, effort: str | None = None) -> LoopResult:
    """Run one task for ROUTE and return the submitted answer. Raise ApiError when it cannot be answered.

    EFFORT is the reasoning effort the CLI would use (low, medium, high, ...). A model that does not take it
    answers without it.
    """
    tools: list[ToolSpec] = [*TOOL_SPECS, ToolSpec(SUBMIT_TOOL, SUBMIT_DESCRIPTION, schema)]
    adapter = make_adapter(route, tools, system + API_INSTRUCTIONS,
                           max_output_tokens=limits.max_output_tokens, timeout=timeout, effort=effort)
    try:
        return await asyncio.wait_for(
            run_loop(adapter, schema=schema, sandbox=sandbox, limits=limits, user_text=user, progress=progress),
            timeout=timeout,
        )
    except asyncio.TimeoutError as exc:
        log.warning("model API question did not finish within %.0f s", timeout)
        raise ApiError("api_timeout", f"the model did not finish within {timeout:.0f}s; "
                                      "ask a narrower question", retryable=True) from exc
