"""The agent loop: tool calls, the submit contract, nudges, and every limit, with a scripted model."""

from __future__ import annotations

import asyncio
import importlib.util
import tempfile
import unittest
from pathlib import Path
from typing import Any

from engine.api.types import INVALID_ARGUMENTS, ApiError, Limits, ToolCall, ToolReply, Turn, Usage

HAVE_JSONSCHEMA = importlib.util.find_spec("jsonschema") is not None
SCHEMA: dict[str, Any] = {
    "type": "object",
    "properties": {"answer": {"type": "string"}},
    "required": ["answer"],
}
LIMITS = Limits(max_turns=10, max_tool_calls=10, max_tokens=10_000, max_output_tokens=1000)


def _submit(call_id: str, answer: Any = "yes") -> ToolCall:
    return ToolCall(id=call_id, name="submit_result", input={"answer": answer})


class ScriptedAdapter:
    """Returns the scripted turns in order, and records the replies it was given."""

    def __init__(self, turns: list[Turn]) -> None:
        self._turns = list(turns)
        self.replies: list[tuple[list[ToolReply], str | None]] = []

    def _next(self) -> Turn:
        return self._turns.pop(0)

    async def start(self, user_text: str) -> Turn:
        self.user_text = user_text
        return self._next()

    async def reply(self, replies: list[ToolReply], note: str | None) -> Turn:
        self.replies.append((replies, note))
        return self._next()


def _turn(*calls: ToolCall, text: str = "", tokens: int = 10, truncated: bool = False) -> Turn:
    return Turn(text=text, calls=list(calls), usage=Usage(tokens, 0), truncated=truncated)


@unittest.skipUnless(HAVE_JSONSCHEMA, "jsonschema is not installed")
class LoopTests(unittest.TestCase):
    def setUp(self) -> None:
        from engine.api.loop import run_loop
        from engine.api.sandbox import Sandbox

        self.run_loop = run_loop
        self._tmp = tempfile.TemporaryDirectory()
        self.root = Path(self._tmp.name).resolve()
        (self.root / "a.py").write_text("def f():\n    return 1\n", encoding="utf-8")
        self.sandbox = Sandbox(self.root)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def _run(self, adapter: ScriptedAdapter, limits: Limits = LIMITS) -> Any:
        return asyncio.run(self.run_loop(adapter, schema=SCHEMA, sandbox=self.sandbox, limits=limits,
                                         user_text="question", progress=lambda chars: None))

    def test_a_valid_submit_ends_the_loop_at_once(self) -> None:
        result = self._run(ScriptedAdapter([_turn(_submit("s1", "it returns 1"))]))
        self.assertEqual(result.structured, {"answer": "it returns 1"})
        self.assertEqual((result.turns, result.tool_calls), (1, 0))

    def test_a_read_is_run_and_its_text_is_sent_back_before_the_answer(self) -> None:
        read = ToolCall(id="r1", name="Read", input={"file_path": "a.py"})
        adapter = ScriptedAdapter([_turn(read), _turn(_submit("s1"))])
        result = self._run(adapter)
        self.assertEqual(result.tool_calls, 1)
        replies, note = adapter.replies[0]
        self.assertIsNone(note)
        self.assertEqual(replies[0].call_id, "r1")
        self.assertIn("return 1", replies[0].content)
        self.assertFalse(replies[0].is_error)

    def test_an_answer_that_does_not_match_the_schema_is_sent_back_and_the_model_may_correct_it(self) -> None:
        adapter = ScriptedAdapter([_turn(_submit("s1", answer=42)), _turn(_submit("s2", "fixed"))])
        result = self._run(adapter)
        self.assertEqual(result.structured, {"answer": "fixed"})
        replies, _ = adapter.replies[0]
        self.assertTrue(replies[0].is_error)
        self.assertIn("Not accepted", replies[0].content)
        self.assertIn("answer", replies[0].content)

    def test_arguments_that_are_not_valid_json_are_sent_back_as_an_error(self) -> None:
        broken = ToolCall(id="r1", name="Read", input={INVALID_ARGUMENTS: "{oops"})
        adapter = ScriptedAdapter([_turn(broken), _turn(_submit("s1"))])
        self._run(adapter)
        replies, _ = adapter.replies[0]
        self.assertTrue(replies[0].is_error)
        self.assertIn("not valid JSON", replies[0].content)

    def test_a_reply_without_a_call_is_nudged_to_submit(self) -> None:
        adapter = ScriptedAdapter([_turn(text="Here is my answer in prose"), _turn(_submit("s1"))])
        result = self._run(adapter)
        self.assertEqual(result.structured, {"answer": "yes"})
        _, note = adapter.replies[0]
        self.assertIn("submit_result", note or "")

    def test_a_model_that_never_submits_fails_after_two_nudges(self) -> None:
        adapter = ScriptedAdapter([_turn(text="one"), _turn(text="two"), _turn(text="three")])
        with self.assertRaises(ApiError) as caught:
            self._run(adapter)
        self.assertEqual(caught.exception.code, "invalid_response")

    def test_the_token_limit_stops_the_question_with_an_error(self) -> None:
        read = ToolCall(id="r1", name="Read", input={"file_path": "a.py"})
        adapter = ScriptedAdapter([_turn(read, tokens=6000), _turn(read, tokens=6000), _turn(_submit("s1"))])
        with self.assertRaises(ApiError) as caught:
            self._run(adapter)
        self.assertEqual(caught.exception.code, "api_token_limit")
        self.assertFalse(caught.exception.retryable)

    def test_the_turn_limit_stops_the_question_with_an_error(self) -> None:
        read = ToolCall(id="r1", name="Read", input={"file_path": "a.py"})
        adapter = ScriptedAdapter([_turn(read, tokens=1) for _ in range(5)])
        with self.assertRaises(ApiError) as caught:
            self._run(adapter, Limits(max_turns=3, max_tool_calls=99, max_tokens=99_999, max_output_tokens=1))
        self.assertEqual(caught.exception.code, "api_turn_limit")

    def test_the_tool_call_limit_stops_the_question_with_an_error(self) -> None:
        reads = [ToolCall(id=f"r{n}", name="Read", input={"file_path": "a.py"}) for n in range(3)]
        adapter = ScriptedAdapter([_turn(*reads, tokens=1)])
        with self.assertRaises(ApiError) as caught:
            self._run(adapter, Limits(max_turns=9, max_tool_calls=2, max_tokens=99_999, max_output_tokens=1))
        self.assertEqual(caught.exception.code, "api_tool_limit")

    def test_a_reply_cut_at_the_output_limit_is_an_error(self) -> None:
        with self.assertRaises(ApiError) as caught:
            self._run(ScriptedAdapter([_turn(text="cut off", truncated=True)]))
        self.assertEqual(caught.exception.code, "api_output_limit")

    def test_a_tool_that_fails_is_reported_to_the_model_as_an_error_and_the_loop_goes_on(self) -> None:
        missing = ToolCall(id="r1", name="Read", input={"file_path": "missing.py"})
        adapter = ScriptedAdapter([_turn(missing), _turn(_submit("s1"))])
        self._run(adapter)
        replies, _ = adapter.replies[0]
        self.assertTrue(replies[0].is_error)


@unittest.skipUnless(HAVE_JSONSCHEMA, "jsonschema is not installed")
class ProgressTests(unittest.TestCase):
    def test_progress_reports_the_characters_read_and_the_steps_taken(self) -> None:
        from engine.api.loop import run_loop
        from engine.api.sandbox import Sandbox

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            (root / "a.py").write_text("def f():\n    return 1\n", encoding="utf-8")
            read = ToolCall(id="r1", name="Read", input={"file_path": "a.py"})
            submit = ToolCall(id="s1", name="submit_result", input={"answer": "yes"})
            adapter = ScriptedAdapter([_turn(read), _turn(submit)])
            reports: list[dict[str, int]] = []
            result = asyncio.run(run_loop(adapter, schema=SCHEMA, sandbox=Sandbox(root), limits=LIMITS,
                                          user_text="question", progress=reports.append))
        self.assertEqual(result.structured, {"answer": "yes"})
        self.assertEqual(len(reports), 1)
        self.assertEqual((reports[0]["turns"], reports[0]["tool_calls"]), (1, 1))
        self.assertGreater(reports[0]["chars"], 0)


class ValidatorTests(unittest.TestCase):
    @unittest.skipUnless(HAVE_JSONSCHEMA, "jsonschema is not installed")
    def test_the_first_problem_names_the_field(self) -> None:
        from jsonschema import Draft202012Validator

        from engine.api.loop import first_error

        validator = Draft202012Validator(SCHEMA)
        self.assertIsNone(first_error(validator, {"answer": "x"}))
        self.assertIn("answer", first_error(validator, {"answer": 3}) or "")
        self.assertIn("answer", first_error(validator, {}) or "")


if __name__ == "__main__":
    unittest.main()
