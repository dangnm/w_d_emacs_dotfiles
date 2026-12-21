"""Unit tests for the pure parts of the engine: parsing, validation, context, prompts, cache, sessions."""

from __future__ import annotations

import json
import tempfile
import unittest
from pathlib import Path

from engine import project_text
from engine.cache import ExplanationCache, make_key, project_folder
from engine.diagrams import (
    MAX_DIAGRAM_CHARS,
    MAX_LINKS,
    RENDERER_LINE,
    Diagram,
    Link,
    carry_links,
    complete_links,
    dropped_link_elements,
    escape_arrow_quotes,
    flow_problem,
    linked_files,
    link_line,
    normalize_diagrams,
    number_unlabelled_links,
    quote_arrow_labels,
    read_jump_links,
    ready_for_flow,
    set_number,
    ui_label_problem,
    unlinked_file_labels,
    with_autonumber,
    with_links,
)
from engine.models.schema import FOLLOW_UP_SCHEMA
from engine.claude.cli import REQUIRED_FLAGS, build_argv, build_env, locate_claude, probe_claude
from engine.claude.session import SessionStore
from engine.claude.stream_parser import StreamParser
from engine.config import DENIED_TOOLS, MAX_SNIPPET_CHARS, READ_ONLY_TOOLS
from engine.context.collector import collect_context, render_numbered, split_lines
from engine.models.request import BadRequest, Target, parse_explain
from engine.org import ChangedAnswer, Document, DetailLine, DocumentError, Question, Section, document_from_payload
from engine.org import parse as parse_document
from engine.org import render as render_document
from engine.models.response import (
    NO_DETAIL_TEXT,
    InvalidResponse,
    detail_fingerprint,
    normalize_answer,
    normalize_detail,
    normalize_output,
    normalize_section_explanation,
    normalize_summary,
    parse_structured,
)
from engine.orchestrator import _carry_details, _carry_questions, _detail_pieces, _flow_problem_of, _split_range
from engine.prompts import PromptError, build_system_prompt, build_user_prompt, prompt_fingerprint, render
from tests.helpers import FAKE_CLAUDE, explain_message, make_project

FIXTURES = Path(__file__).resolve().parent / "fixtures"
# A well-formed explanation key. The engine checks only its shape, not that it is cached.
KEY = "a" * 64


class StreamParserTests(unittest.TestCase):
    def test_structured_stream_from_real_cli_output(self) -> None:
        parser = StreamParser()
        for line in (FIXTURES / "real_stream_structured.jsonl").read_text(encoding="utf-8").splitlines():
            parser.feed(line)
        state = parser.state
        self.assertTrue(state.session_id)  # a real UUID from the captured run
        self.assertEqual(state.model, "claude-haiku-5-5")
        self.assertGreater(state.output_chars, 0)
        self.assertIsNotNone(state.result)
        self.assertFalse(state.result["is_error"])
        structured = state.result["structured_output"]
        self.assertEqual(structured["sections"][0]["source_start"], 1)
        self.assertEqual(state.malformed_lines, 0)

    def test_thinking_deltas_are_not_counted_as_output(self) -> None:
        parser = StreamParser()
        parser.feed(json.dumps({"type": "stream_event", "event": {
            "type": "content_block_delta", "index": 0,
            "delta": {"type": "thinking_delta", "thinking": "a very long private thought"}}}))
        self.assertEqual(parser.state.output_chars, 0)

    def test_text_stream_from_real_cli_output(self) -> None:
        parser = StreamParser()
        for line in (FIXTURES / "real_stream_text.jsonl").read_text(encoding="utf-8").splitlines():
            parser.feed(line)
        self.assertEqual(parser.state.result["result"], "PONG")
        self.assertEqual(parser.state.output_chars, len("PONG"))

    def test_progress_callback_receives_state(self) -> None:
        seen: list[int] = []
        parser = StreamParser(on_progress=lambda state: seen.append(state.output_chars))
        parser.feed(json.dumps({"type": "stream_event", "event": {
            "type": "content_block_delta", "index": 0,
            "delta": {"type": "input_json_delta", "partial_json": "abcd"}}}))
        self.assertEqual(seen, [4])

    def test_bad_lines_never_raise(self) -> None:
        parser = StreamParser()
        for raw in (b"", b"not json", b"[1,2]", b"\xff\xfe", b'{"type": 5}'):
            parser.feed(raw)
        self.assertGreaterEqual(parser.state.malformed_lines, 3)

    def test_api_error_is_recorded(self) -> None:
        parser = StreamParser()
        parser.feed(json.dumps({"type": "assistant", "is_api_error_message": True, "api_error_status": 400,
                                "message": {"content": [{"type": "text", "text": "Credit balance is too low"}]}}))
        self.assertEqual(parser.state.api_error["message"], "Credit balance is too low")


class RequestValidationTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.root = Path(self._tmp.name).resolve()
        self.source = make_project(self.root)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def test_valid_request_is_parsed(self) -> None:
        req = parse_explain(explain_message(self.root, self.source, target=(1, 3), task="explain_block"))
        self.assertEqual(req.task, "explain_block")
        self.assertEqual(req.target, Target(1, 3))
        self.assertEqual(req.file_relpath, "lisp/sample.el")
        self.assertEqual(req.timeout, 30)

    def test_explain_file_always_covers_the_whole_file(self) -> None:
        # The client's target is ignored for explain_file: the file is the target.
        req = parse_explain(explain_message(self.root, self.source, target=(3, 3), task="explain_file"))
        self.assertEqual(req.target, Target(1, 7))

    def test_explain_file_rejects_files_over_the_limit(self) -> None:
        from engine.config import MAX_FILE_CHARS

        huge = "(setq x 1)\n" * (MAX_FILE_CHARS // 10 + 10)
        with self.assertRaises(BadRequest) as ctx:
            parse_explain(explain_message(self.root, self.source, content=huge, task="explain_file"))
        self.assertEqual(ctx.exception.details.get("reason"), "file_too_large")

    def test_explain_block_still_checks_the_target(self) -> None:
        with self.assertRaises(BadRequest):
            parse_explain(explain_message(self.root, self.source, target=(1, 999), task="explain_block"))

    def test_file_outside_project_is_rejected(self) -> None:
        outside = self.root.parent / "elsewhere.el"
        with self.assertRaises(BadRequest) as ctx:
            parse_explain(explain_message(self.root, self.source, file=str(outside)))
        self.assertEqual(ctx.exception.details.get("reason"), "file_outside_project")

    def test_traversal_is_rejected(self) -> None:
        bad = str(self.root / "lisp" / ".." / ".." / "etc" / "passwd")
        with self.assertRaises(BadRequest):
            parse_explain(explain_message(self.root, self.source, file=bad))

    def test_unknown_task_is_rejected(self) -> None:
        with self.assertRaises(BadRequest):
            parse_explain(explain_message(self.root, self.source, task="trace_call"))

    def test_target_out_of_range_is_rejected(self) -> None:
        with self.assertRaises(BadRequest):
            parse_explain(explain_message(self.root, self.source, target=(1, 999), task="explain_block"))
        with self.assertRaises(BadRequest):
            parse_explain(explain_message(self.root, self.source, target=(5, 2), task="explain_block"))

    def test_boolean_line_numbers_are_rejected(self) -> None:
        msg = explain_message(self.root, self.source, task="explain_block")
        msg["target"] = {"start_line": True, "end_line": True}
        with self.assertRaises(BadRequest):
            parse_explain(msg)

    def test_relative_paths_are_rejected(self) -> None:
        msg = explain_message(self.root, self.source)
        msg["project_root"] = "relative/dir"
        with self.assertRaises(BadRequest):
            parse_explain(msg)

    def test_oversized_content_is_rejected(self) -> None:
        big = "x" * (2 * 1024 * 1024 + 1)
        msg = explain_message(self.root, self.source, content=big, target=(1, 1))
        with self.assertRaises(BadRequest) as ctx:
            parse_explain(msg)
        self.assertEqual(ctx.exception.details.get("reason"), "content_too_large")

    def test_model_flag_injection_is_rejected(self) -> None:
        with self.assertRaises(BadRequest):
            parse_explain(explain_message(self.root, self.source, model="--dangerously-skip-permissions"))

    def test_timeout_is_clamped(self) -> None:
        low = parse_explain(explain_message(self.root, self.source, timeout=0))
        high = parse_explain(explain_message(self.root, self.source, timeout=10**9))
        self.assertEqual(low.timeout, 5.0)
        self.assertEqual(high.timeout, 900.0)

    def test_point_line_out_of_range_is_dropped_not_fatal(self) -> None:
        req = parse_explain(explain_message(self.root, self.source, point_line=10_000))
        self.assertIsNone(req.point_line)




class ResponseValidationTests(unittest.TestCase):
    TARGET = Target(1, 2)

    def test_valid_sections_get_stable_ids(self) -> None:
        raw = {"summary": "s", "sections": [
            {"source_start": 1, "source_end": 1, "title": "A", "explanation": "a"},
            {"source_start": 2, "source_end": 2, "title": "B", "explanation": "b"},
        ]}
        payload = normalize_output(raw, total_lines=6, target=self.TARGET, snapshot_hash="abcdef1234")
        self.assertEqual([s["id"] for s in payload.sections], ["abcdef12-s1", "abcdef12-s2"])
        self.assertEqual(payload.warnings, [])

    def test_out_of_bounds_section_is_dropped_with_warning(self) -> None:
        raw = {"summary": "s", "sections": [
            {"source_start": 1, "source_end": 1, "title": "A", "explanation": "a"},
            {"source_start": 9000, "source_end": 9001, "title": "B", "explanation": "b"},
        ]}
        payload = normalize_output(raw, total_lines=6, target=self.TARGET, snapshot_hash="ff")
        self.assertEqual(len(payload.sections), 1)
        codes = [w["code"] for w in payload.warnings]
        self.assertIn("range_out_of_bounds", codes)

    def test_reversed_and_non_integer_ranges_are_dropped(self) -> None:
        raw = {"summary": "s", "sections": [
            {"source_start": 3, "source_end": 2, "title": "A", "explanation": "a"},
            {"source_start": "1", "source_end": 1, "title": "B", "explanation": "b"},
            {"source_start": True, "source_end": 1, "title": "C", "explanation": "c"},
        ]}
        payload = normalize_output(raw, total_lines=6, target=self.TARGET, snapshot_hash="ff")
        self.assertEqual(payload.sections, [])
        self.assertIn("no_valid_sections", [w["code"] for w in payload.warnings])

    def test_overlapping_and_context_sections_are_kept_without_warnings(self) -> None:
        raw = {"summary": "s", "sections": [
            {"source_start": 1, "source_end": 3, "title": "A", "explanation": "a"},
            {"source_start": 2, "source_end": 2, "title": "B", "explanation": "b"},
            {"source_start": 5, "source_end": 5, "title": "C", "explanation": "c"},
        ]}
        payload = normalize_output(raw, total_lines=6, target=self.TARGET, snapshot_hash="ff")
        self.assertEqual(len(payload.sections), 3)
        self.assertEqual(payload.warnings, [])

    def test_empty_explanation_is_flagged_on_its_section(self) -> None:
        raw = {"summary": "s", "sections": [
            {"source_start": 1, "source_end": 1, "title": "A", "explanation": "   "},
        ]}
        payload = normalize_output(raw, total_lines=6, target=self.TARGET, snapshot_hash="ff")
        self.assertEqual(payload.warnings[0]["code"], "empty_explanation")
        self.assertEqual(payload.warnings[0]["section_id"], "ff-s1")

    def test_sections_are_sorted(self) -> None:
        raw = {"summary": "s", "sections": [
            {"source_start": 2, "source_end": 2, "title": "B", "explanation": "b"},
            {"source_start": 1, "source_end": 1, "title": "A", "explanation": "a"},
        ]}
        payload = normalize_output(raw, total_lines=6, target=self.TARGET, snapshot_hash="ff")
        self.assertEqual([s["source_start"] for s in payload.sections], [1, 2])

    def test_missing_summary_is_invalid(self) -> None:
        with self.assertRaises(InvalidResponse):
            normalize_output({"sections": []}, total_lines=3, target=self.TARGET, snapshot_hash="ff")

    def test_parse_structured_prefers_structured_output(self) -> None:
        self.assertEqual(parse_structured({"summary": "x"}, "garbage"), {"summary": "x"})

    def test_parse_structured_accepts_fenced_json_text(self) -> None:
        text = "```json\n{\"summary\": \"hi\", \"sections\": []}\n```"
        self.assertEqual(parse_structured(None, text)["summary"], "hi")

    def test_parse_structured_rejects_non_json(self) -> None:
        with self.assertRaises(InvalidResponse):
            parse_structured(None, "Đây không phải JSON.")
        with self.assertRaises(InvalidResponse):
            parse_structured(None, None)


class ContextTests(unittest.TestCase):
    def test_split_matches_emacs_line_counting(self) -> None:
        self.assertEqual(split_lines("a\nb\n"), ["a", "b", ""])  # Emacs: 3 lines
        self.assertEqual(split_lines("a\x0cb"), ["a\x0cb"])  # form feed is not a line break
        self.assertEqual(split_lines(""), [""])

    def test_render_uses_absolute_numbers(self) -> None:
        rendered = render_numbered(["x", "y", "z"], 2, 3)
        self.assertEqual(rendered, "     2| y\n     3| z")

    def test_small_file_is_sent_whole(self) -> None:
        root = Path(tempfile.mkdtemp()).resolve()
        source = make_project(root)
        from engine.models.request import parse_explain as parse

        ctx = collect_context(parse(explain_message(root, source, target=(2, 2))))
        self.assertEqual((ctx.window_start, ctx.window_end), (1, 7))
        self.assertFalse(ctx.truncated)
        self.assertEqual(ctx.total_lines, 7)

    def test_large_file_gets_a_window_around_target(self) -> None:
        root = Path(tempfile.mkdtemp()).resolve()
        source = root / "big.el"
        source.write_text("\n".join(f"(setq v{i} {i})" for i in range(1, 1001)), encoding="utf-8")
        from engine.models.request import parse_explain as parse

        ctx = collect_context(parse(explain_message(root, source, target=(500, 500), task="explain_block")))
        self.assertLessEqual(ctx.window_start, 500)
        self.assertGreaterEqual(ctx.window_end, 500)
        self.assertLess(ctx.window_end - ctx.window_start + 1, 1000)
        self.assertIn("   500| (setq v500 500)", ctx.numbered_snippet)

    def test_explain_file_sends_the_whole_large_file(self) -> None:
        root = Path(tempfile.mkdtemp()).resolve()
        source = root / "big.el"
        source.write_text("\n".join(f"(setq v{i} {i})" for i in range(1, 1001)), encoding="utf-8")
        from engine.models.request import parse_explain as parse

        ctx = collect_context(parse(explain_message(root, source, task="explain_file")))
        self.assertEqual((ctx.window_start, ctx.window_end), (1, 1000))
        self.assertFalse(ctx.truncated)
        self.assertIn("     1| (setq v1 1)", ctx.numbered_snippet)
        self.assertIn("  1000| (setq v1000 1000)", ctx.numbered_snippet)

    def test_character_budget_never_drops_the_target(self) -> None:
        root = Path(tempfile.mkdtemp()).resolve()
        source = root / "wide.el"
        long_line = "(setq value \"" + "z" * 500 + "\")"
        source.write_text("\n".join(long_line for _ in range(400)), encoding="utf-8")
        from engine.models.request import parse_explain as parse

        ctx = collect_context(parse(explain_message(root, source, target=(200, 200), task="explain_block")))
        self.assertTrue(ctx.truncated)
        self.assertLessEqual(len(ctx.numbered_snippet), MAX_SNIPPET_CHARS + 50)
        self.assertLessEqual(ctx.window_start, 200)
        self.assertGreaterEqual(ctx.window_end, 200)


class PromptTests(unittest.TestCase):
    def test_render_replaces_every_placeholder_once(self) -> None:
        self.assertEqual(render("a {{x}} b {{y}}", {"x": "1", "y": "2"}), "a 1 b 2")

    def test_values_with_braces_are_not_expanded_again(self) -> None:
        self.assertEqual(render("code: {{snippet}}", {"snippet": "{{y}} {x}"}), "code: {{y}} {x}")

    def test_missing_value_raises(self) -> None:
        with self.assertRaises(PromptError):
            render("{{missing}}", {})

    def test_system_prompt_names_the_output_language(self) -> None:
        prompt = build_system_prompt("Vietnamese")
        self.assertIn("Vietnamese", prompt)
        self.assertNotIn("{{", prompt)
        self.assertIn("READ-ONLY", prompt)

    def test_user_prompt_contains_snippet_and_target(self) -> None:
        values = {
            "task_title": "explain file", "file": "lisp/sample.el", "language": "emacs-lisp",
            "project_root": "/p", "target_start": "2", "target_end": "2", "point_line": "2",
            "symbol": "greet", "symbol_note": ", symbol: greet", "window_start": "1", "window_end": "7",
            "total_lines": "7", "truncated_note": "", "snippet": "     2| body",
        }
        prompt = build_user_prompt("explain_file", values)
        self.assertIn("Target lines: 2-2", prompt)
        self.assertIn("     2| body", prompt)
        self.assertNotIn("{{", prompt)

    def test_detail_prompt_asks_why_each_line_exists_and_what_breaks_without_it(self) -> None:
        values = {
            "target_start": "5", "target_end": "6", "file": "lisp/sample.el", "language": "emacs-lisp",
            "project_root": "/p", "window_start": "1", "window_end": "9", "total_lines": "9",
            "truncated_note": "", "snippet": "     5| (setq x 1)", "section_explanation": "Sets up the state.",
        }
        prompt = build_user_prompt("explain_detail", values)
        self.assertIn("Sets up the state.", prompt)  # the group's explanation is context for the model
        self.assertIn('starts with "Without it,"', prompt)
        self.assertIn("exactly two plain sentences", prompt)
        self.assertIn("Search the project for each of those names", prompt)  # other files show the decision
        self.assertIn("The first sentence gives the decision", prompt)
        self.assertNotIn("{{", prompt)

    def test_detail_prompt_requires_the_section_explanation_value(self) -> None:
        values = {
            "target_start": "5", "target_end": "6", "file": "f", "language": "l", "project_root": "/p",
            "window_start": "1", "window_end": "9", "total_lines": "9", "truncated_note": "", "snippet": "",
        }
        with self.assertRaises(PromptError):
            build_user_prompt("explain_detail", values)

    def test_fingerprint_depends_on_task(self) -> None:
        self.assertNotEqual(prompt_fingerprint("explain_file"), prompt_fingerprint("explain_function"))

    def test_unknown_task_is_rejected(self) -> None:
        with self.assertRaises(PromptError):
            build_user_prompt("trace_call", {})


class CliArgvTests(unittest.TestCase):
    def _argv(self, **overrides: object) -> list[str]:
        values: dict[str, object] = {
            "json_schema": "{}", "system_prompt": "sys", "session_id": "sid-1", "resume": False,
            "max_budget_usd": 0.5, "model": None,
        }
        values.update(overrides)
        return build_argv("/bin/claude", **values)  # type: ignore[arg-type]

    def test_read_only_flags_are_present(self) -> None:
        argv = self._argv()
        self.assertIn("--restricted", argv)
        self.assertEqual(argv[argv.index("--tools") + 1], ",".join(READ_ONLY_TOOLS))
        self.assertEqual(argv[argv.index("--allowedTools") + 1], ",".join(READ_ONLY_TOOLS))
        self.assertEqual(argv[argv.index("--permission-mode") + 1], "dontAsk")
        self.assertEqual(argv[argv.index("--permission-prompts") + 1], "none")
        denied = argv[argv.index("--disallowedTools") + 1].split(",")
        for tool in ("Bash", "Edit", "Write", "NotebookEdit"):
            self.assertIn(tool, denied)
        self.assertEqual(set(denied), set(DENIED_TOOLS))

    def test_never_skips_permissions(self) -> None:
        self.assertNotIn("--dangerously-skip-permissions", self._argv())
        self.assertNotIn("bypassPermissions", self._argv())

    def test_session_flags(self) -> None:
        fresh = self._argv(resume=False)
        self.assertEqual(fresh[fresh.index("--session-id") + 1], "sid-1")
        self.assertNotIn("--resume", fresh)
        resumed = self._argv(resume=True)
        self.assertEqual(resumed[resumed.index("--resume") + 1], "sid-1")
        self.assertNotIn("--session-id", resumed)

    def test_model_only_when_given(self) -> None:
        self.assertNotIn("--model", self._argv())
        argv = self._argv(model="sonnet")
        self.assertEqual(argv[argv.index("--model") + 1], "sonnet")

    def test_effort_is_passed_and_validated(self) -> None:
        self.assertNotIn("--effort", self._argv())
        argv = self._argv(effort="low")
        self.assertEqual(argv[argv.index("--effort") + 1], "low")
        with self.assertRaises(ValueError):
            self._argv(effort="--dangerously-skip-permissions")

    def test_prompt_is_never_a_positional_argument(self) -> None:
        argv = self._argv()
        self.assertFalse(any("hello" in part for part in argv))

    def test_fake_cli_satisfies_required_flags(self) -> None:
        info = probe_claude(str(FAKE_CLAUDE))
        self.assertTrue(info.flags_ok, info.missing_flags)
        self.assertEqual(info.version, "2.1.330")
        self.assertEqual(set(REQUIRED_FLAGS) - set(info.missing_flags), set(REQUIRED_FLAGS))

    def test_probe_reports_missing_flags(self) -> None:
        # A binary whose help lacks flags should be reported, not trusted.
        info = probe_claude("/bin/echo")
        self.assertFalse(info.flags_ok)
        self.assertTrue(info.missing_flags)

    def test_locate_claude_missing(self) -> None:
        self.assertIsNone(locate_claude("/definitely/not/here/claude"))

    def test_locate_claude_finds_a_bare_name_on_path(self) -> None:
        # The frontend passes the bare name "claude" when only PATH has it.
        found = locate_claude("sh")
        self.assertIsNotNone(found)
        self.assertTrue(found.startswith("/"))

    def test_build_env_drops_named_variables(self) -> None:
        env = build_env({"ANTHROPIC_API_KEY": "k", "PATH": "/bin"}, ("ANTHROPIC_API_KEY",))
        self.assertNotIn("ANTHROPIC_API_KEY", env)
        self.assertEqual(env["PATH"], "/bin")


    def test_extra_folders_are_passed_with_add_dir_last(self) -> None:
        argv = self._argv(extra_dirs=("/abs/frontend", "/abs/other"))
        self.assertEqual(argv[-3:], ["--add-dir", "/abs/frontend", "/abs/other"])
        self.assertIn("--restricted", argv)

    def test_without_extra_folders_there_is_no_add_dir(self) -> None:
        self.assertNotIn("--add-dir", self._argv())


class SessionStoreTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.path = Path(self._tmp.name) / "sessions.json"

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def test_ensure_creates_and_reuses_one_id(self) -> None:
        store = SessionStore(self.path)
        first = store.ensure("/proj")
        second = store.ensure("/proj")
        self.assertEqual(first.session_id, second.session_id)
        self.assertFalse(first.resume)

    def test_ensure_persists_before_the_call(self) -> None:
        store = SessionStore(self.path)
        ref = store.ensure("/proj")
        self.assertEqual(SessionStore(self.path).ensure("/proj").session_id, ref.session_id)

    def test_mark_started_switches_to_resume(self) -> None:
        store = SessionStore(self.path)
        ref = store.ensure("/proj")
        store.mark_started("/proj", ref.session_id)
        self.assertTrue(SessionStore(self.path).ensure("/proj").resume)

    def test_reset_forgets_the_project(self) -> None:
        store = SessionStore(self.path)
        store.ensure("/proj")
        self.assertTrue(store.reset("/proj"))
        self.assertFalse(store.reset("/proj"))
        self.assertFalse(store.ensure("/proj").resume)

    def test_corrupt_file_is_ignored(self) -> None:
        self.path.write_text("{not json", encoding="utf-8")
        store = SessionStore(self.path)
        self.assertEqual(store.snapshot(), [])
        self.assertFalse(store.ensure("/proj").resume)

    def test_projects_are_independent(self) -> None:
        store = SessionStore(self.path)
        a = store.ensure("/a").session_id
        b = store.ensure("/b").session_id
        self.assertNotEqual(a, b)

    def test_language_change_starts_a_new_session(self) -> None:
        store = SessionStore(self.path)
        vi = store.ensure("/proj", "Vietnamese")
        store.mark_started("/proj", vi.session_id, "Vietnamese")
        en = store.ensure("/proj", "English")
        self.assertNotEqual(en.session_id, vi.session_id)
        self.assertFalse(en.resume)
        store.mark_started("/proj", en.session_id, "English")
        self.assertTrue(SessionStore(self.path).ensure("/proj", "English").resume)
        self.assertEqual(store.snapshot()[0]["language"], "English")


class FollowUpRequestTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        base = Path(self._tmp.name).resolve()
        self.root = base / "project"
        self.root.mkdir()
        self.source = make_project(self.root)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def test_follow_up_is_parsed_with_its_question_and_section(self) -> None:
        req = parse_explain(explain_message(self.root, self.source, task="follow_up", target=(2, 3),
                                            question="  Explain more about this?  ", explanation_key=KEY))
        self.assertEqual(req.task, "follow_up")
        self.assertEqual(req.target, Target(2, 3))
        self.assertEqual(req.question, "Explain more about this?")
        self.assertEqual(req.explanation_key, KEY)

    def test_follow_up_needs_a_question(self) -> None:
        with self.assertRaises(BadRequest):
            parse_explain(explain_message(self.root, self.source, task="follow_up", target=(2, 3),
                                          question="   ", explanation_key=KEY))

    def test_follow_up_target_must_be_inside_the_file(self) -> None:
        with self.assertRaises(BadRequest):
            parse_explain(explain_message(self.root, self.source, task="follow_up", target=(900, 901),
                                          question="why?", explanation_key=KEY))

    def test_follow_up_needs_the_explanation_key(self) -> None:
        with self.assertRaises(BadRequest):
            parse_explain(explain_message(self.root, self.source, task="follow_up", target=(2, 3),
                                          question="why?"))

    def test_explanation_key_must_be_a_cache_key(self) -> None:
        # The key becomes a file name, so anything but 64 hex digits is refused.
        for bad in ("../../etc/passwd", "A" * 64, "a" * 63, "g" * 64):
            with self.subTest(bad=bad), self.assertRaises(BadRequest):
                parse_explain(explain_message(self.root, self.source, task="follow_up", target=(2, 3),
                                              question="why?", explanation_key=bad))

    def test_delete_needs_the_question_time_and_explanation_key(self) -> None:
        with self.assertRaises(BadRequest):
            parse_explain(explain_message(self.root, self.source, task="delete_question", target=(2, 3),
                                          explanation_key=KEY))
        req = parse_explain(explain_message(self.root, self.source, task="delete_question", target=(2, 3),
                                            explanation_key=KEY, question_at="2026-11-22T10:00:00.000001+00:00"))
        self.assertEqual(req.question_at, "2026-11-22T10:00:00.000001+00:00")
        self.assertEqual(req.explanation_key, KEY)

    def test_summary_takes_an_optional_line_inside_the_target(self) -> None:
        req = parse_explain(explain_message(self.root, self.source, task="summarize_questions", target=(2, 3),
                                            explanation_key=KEY))
        self.assertEqual((req.task, req.line), ("summarize_questions", None))
        req = parse_explain(explain_message(self.root, self.source, task="summarize_questions", target=(2, 3),
                                            explanation_key=KEY, line=3))
        self.assertEqual(req.line, 3)
        with self.assertRaises(BadRequest):
            parse_explain(explain_message(self.root, self.source, task="summarize_questions", target=(2, 3),
                                          explanation_key=KEY, line=5))

    def test_summary_needs_a_question_and_an_answer(self) -> None:
        self.assertEqual(normalize_summary({"question": "  What   does it do? ", "answer": " It adds. "}),
                         ("What does it do?", "It adds."))
        for bad in ({"question": "", "answer": "x"}, {"question": "q", "answer": "  "}, {"answer": "x"}):
            with self.subTest(bad=bad), self.assertRaises(InvalidResponse):
                normalize_summary(bad)

    def test_other_tasks_carry_no_question(self) -> None:
        req = parse_explain(explain_message(self.root, self.source, target=(1, 3), task="explain_block"))
        self.assertIsNone(req.question)


class OrgDocumentTests(unittest.TestCase):
    @staticmethod
    def _sample() -> Document:
        return Document(
            file="lisp/sample.el",
            project="/home/me/dotfiles",
            key="c" * 64,
            model="default",
            summary="A small file.",
            sections=[
                Section(
                    id="abc-s1", source_start=1, source_end=2, title="Greet",
                    explanation="Says hello.\n\nUses =message=.",
                    followups=[Question("Why message?", "It prints.", "2026-11-22T10:00:00.000001+00:00")],
                ),
                Section(
                    id="abc-s2", source_start=4, source_end=5, title="",
                    explanation="Adds two numbers.",
                    refreshed_at="2026-11-22T11:00:00.000001+00:00",
                ),
            ],
            dependencies=["subr-x"],
            warnings=[{"code": "empty_explanation", "message": "a section has no explanation", "section_id": None}],
        )

    def test_each_section_is_a_heading_with_its_questions_nested_under_it(self) -> None:
        text = render_document(self._sample())
        self.assertTrue(text.startswith("#+TITLE: lisp/sample.el\n"))
        self.assertIn("\n* Lines 1–2 · Greet\n", text)
        self.assertIn("\n** Question: Why message?\n", text)
        self.assertIn("\n* Lines 4–5\n", text)
        self.assertIn(":SECTION_ID: abc-s2\n", text)
        self.assertIn(":REFRESHED: 2026-11-22T11:00:00.000001+00:00\n", text)

    def test_parse_reads_back_what_render_wrote(self) -> None:
        doc = self._sample()
        self.assertEqual(parse_document(render_document(doc)), doc)

    def test_text_from_the_model_cannot_start_a_heading_or_drawer(self) -> None:
        hostile = "* Injected\n:END:\n** Question: fake\n#+TITLE: evil\n- item"
        doc = Document(file="f.el", sections=[Section(id="x-s1", source_start=1, source_end=1,
                                                       title="t", explanation=hostile)])
        parsed = parse_document(render_document(doc))
        self.assertEqual(parsed.file, "f.el")
        self.assertEqual([s.id for s in parsed.sections], ["x-s1"])
        self.assertEqual(parsed.sections[0].followups, [])
        self.assertEqual(parsed.sections[0].explanation, hostile)

    def test_text_that_is_not_an_explanation_is_rejected(self) -> None:
        with self.assertRaises(DocumentError):
            parse_document("* Something else\n  body\n")
        summary_only = "* Summary\n  :PROPERTIES:\n  :KIND: summary\n  :END:\n  s\n"
        self.assertEqual(parse_document(summary_only).summary, "s")
        question_under_summary = summary_only + ("** Question: q\n   :PROPERTIES:\n   :KIND: question\n"
                                                 "   :END:\n   a\n")
        with self.assertRaises(DocumentError):
            parse_document(question_under_summary)
        with self.assertRaises(DocumentError):
            parse_document("* Lines 1–2\n  :PROPERTIES:\n  :KIND: section\n  :END:\n  no id\n")
        with self.assertRaises(DocumentError):
            parse_document("* Summary\n  :PROPERTIES:\n  :KIND: summary\n  body\n")

    def test_payload_becomes_sections_and_lists(self) -> None:
        payload = {
            "summary": "S",
            "sections": [{"id": "x-s1", "source_start": 1, "source_end": 2, "title": "T", "explanation": "E"}],
            "dependencies": ["d"],
            "data_flow": [],
            "notes": ["n"],
            "warnings": [{"code": "range_out_of_bounds", "message": "m", "section_id": "x"}],
        }
        doc = document_from_payload(payload, file="a.el")
        self.assertEqual(doc.sections[0].explanation, "E")
        self.assertEqual(doc.dependencies, ["d"])
        self.assertEqual(doc.warnings, [{"code": "range_out_of_bounds", "message": "m", "section_id": None}])
        self.assertIsNotNone(doc.find_section(1, 2))
        self.assertIsNone(doc.find_section(1, 3))

    @staticmethod
    def _detailed() -> Document:
        doc = OrgDocumentTests._sample()
        doc.sections[0].detail = [
            DetailLine(line=1, explanation="Starts the function greet."),
            DetailLine(line=2, explanation="The docstring."),
        ]
        return doc

    def test_detail_is_a_subsection_shown_before_the_questions(self) -> None:
        text = render_document(self._detailed())
        self.assertIn('\n** Detail explanation\n  :PROPERTIES:\n  :KIND: detail\n  :END:\n'
                      '  - 1\n    Starts the function greet.\n'
                      '  - 2\n    The docstring.\n', text)
        self.assertLess(text.index("** Detail explanation"), text.index("** Question: Why message?"))

    def test_detail_reads_back_exactly(self) -> None:
        doc = self._detailed()
        doc.sections[0].detail.append(DetailLine(line=3, explanation="Dereferences; the star is not a list."))
        doc.sections[0].detail_fingerprint = "0123456789ab"
        self.assertEqual(parse_document(render_document(doc)), doc)

    def test_detail_item_is_only_the_line_number_so_the_code_is_not_quoted(self) -> None:
        doc = self._detailed()
        doc.sections[0].detail = [DetailLine(line=5, explanation="Calls foo.")]
        text = render_document(doc)
        self.assertIn("\n  - 5\n    Calls foo.\n", text)
        self.assertNotIn("foo()", text)
        self.assertEqual(parse_document(text).sections[0].detail, [DetailLine(line=5, explanation="Calls foo.")])

    def test_a_detail_item_written_with_its_code_still_reads_back_without_it(self) -> None:
        text = render_document(self._detailed()).replace("  - 1\n", "  - 1 · (defun greet (name)\n", 1)
        self.assertEqual(parse_document(text).sections[0].detail[0],
                         DetailLine(line=1, explanation="Starts the function greet."))

    def test_detail_fingerprint_is_written_on_the_detail_heading_and_read_back(self) -> None:
        doc = self._detailed()
        doc.sections[0].detail_fingerprint = "0123456789ab"
        text = render_document(doc)
        self.assertIn("  :KIND: detail\n  :FINGERPRINT: 0123456789ab\n  :END:\n", text)
        self.assertEqual(parse_document(text).sections[0].detail_fingerprint, "0123456789ab")

    def test_detail_from_the_model_cannot_start_a_heading(self) -> None:
        doc = self._detailed()
        doc.sections[0].detail = [DetailLine(line=4, explanation="** Question: fake")]
        parsed = parse_document(render_document(doc))
        self.assertEqual(parsed.sections[0].detail, [DetailLine(line=4, explanation="** Question: fake")])
        self.assertEqual(parsed.sections[0].followups, doc.sections[0].followups)

    def test_detail_outside_a_section_is_rejected(self) -> None:
        orphan = ("* Summary\n  :PROPERTIES:\n  :KIND: summary\n  :END:\n  s\n\n"
                  "** Detail explanation\n  :PROPERTIES:\n  :KIND: detail\n  :END:\n"
                  "  - 1 · x\n    y\n")
        with self.assertRaises(DocumentError):
            parse_document(orphan)


class DiagramQuestionOrgTests(unittest.TestCase):
    """A question about a diagram is nested under the diagram's node, and the node keeps its link."""

    STAMP = "2026-12-15T10:00:00.000001+00:00"
    LATER = "2026-12-15T10:05:00.000001+00:00"

    @classmethod
    def _section_doc(cls, answer: str, followups: dict[str, list[Question]]) -> Document:
        question = Question("Show the flow", answer, cls.STAMP, diagram_followups=followups)
        return Document(file="lisp/sample.el", sections=[
            Section(id="s1", source_start=1, source_end=2, title="Greet", explanation="Says hello.",
                    followups=[question]),
        ])

    def test_a_diagram_question_is_nested_under_the_diagram_node(self) -> None:
        asked = Question("Who calls it?", "The checkout service.", self.LATER)
        text = render_document(self._section_doc("It shows the flow.\n\nDiagram: [[file:flow.mmd][Flow]]",
                                                 {"flow.mmd": [asked]}))
        self.assertEqual(text.count("Diagram: [[file:flow.mmd]"), 1, "the link is written once, in the node")
        self.assertLess(text.index("*** Diagram: [[file:flow.mmd][Flow]]"), text.index("**** Question: Who calls it?"))
        again = parse_document(text)
        question = again.sections[0].followups[0]
        self.assertEqual(question.answer, "It shows the flow.\n\nDiagram: [[file:flow.mmd][Flow]]")
        self.assertEqual(question.diagram_followups, {"flow.mmd": [asked]})
        self.assertEqual(render_document(again), text)

    def test_an_answer_with_its_link_in_the_text_is_moved_into_a_node(self) -> None:
        # The layout before the node: the link line sits in the answer's text.
        plain = render_document(self._section_doc("It shows the flow.", {}))
        before = plain.replace("  It shows the flow.\n", "  It shows the flow.\n\n  Diagram: [[file:flow.mmd][Flow]]\n", 1)
        self.assertNotEqual(before, plain)
        doc = parse_document(before)
        self.assertEqual(doc.sections[0].followups[0].answer,
                         "It shows the flow.\n\nDiagram: [[file:flow.mmd][Flow]]")
        text = render_document(doc)
        self.assertIn("*** Diagram: [[file:flow.mmd][Flow]]", text)
        self.assertEqual(text.count("Diagram: [[file:flow.mmd]"), 1)

    def test_a_question_about_a_changed_answers_diagram_is_nested_under_its_heading(self) -> None:
        asked = Question("Who calls it?", "The checkout service.", self.LATER)
        answer = ChangedAnswer(title="Flow", question="Show the change",
                               answer="The change adds a retry.\n\nDiagram: [[file:flow.mmd][Flow]]",
                               file="flow.mmd", created_at=self.STAMP, followups=[asked])
        text = render_document(Document(file="lisp/sample.el", changed_files=["lisp/sample.el"],
                                        changed_answers=[answer]))
        self.assertLess(text.index("*** Flow"), text.index("**** Question: Who calls it?"))
        again = parse_document(text)
        self.assertEqual(again.changed_answers[0].followups, [asked])
        self.assertEqual(render_document(again), text)


class LineQuestionTests(unittest.TestCase):
    """A question about one line is written under that line's detail entry."""

    @staticmethod
    def _doc() -> Document:
        section = Section(
            id="s1", source_start=1, source_end=3, title="Greet", explanation="Greets.",
            detail=[DetailLine(1, "Starts greet."), DetailLine(2, "The docstring."), DetailLine(3, "Closes it.")],
            detail_fingerprint="0123456789abcdef",
            followups=[Question("Why greet?", "Because.", "2026-11-22T10:00:00")],
            line_followups=[Question("Why one?", "Because line 1.", "2026-11-22T10:01:00", line=1,
                                     fingerprint="aaaaaaaaaaaaaaaa")],
        )
        return Document(file="sample.el", sections=[section])

    def test_a_line_question_is_written_right_after_its_line_item(self) -> None:
        text = render_document(self._doc())
        self.assertIn("  - 1\n    Starts greet.\n"
                      "    Question about line 1 (asked 2026-11-22T10:01:00, aaaaaaaaaaaaaaaa): Why one?\n"
                      "    :ANSWER:\n"
                      "      Because line 1.\n"
                      "    :END:\n"
                      "  - 2\n    The docstring.\n", text)
        self.assertLess(text.index("Question about line 1 (asked"), text.index("** Question: Why greet?"))

    def test_a_line_question_is_not_a_heading_so_folding_it_cannot_hide_the_items_after_it(self) -> None:
        text = render_document(self._doc())
        self.assertNotIn("*** ", text)
        self.assertIn(":ANSWER:\n      Because line 1.\n    :END:\n  - 2\n", text)

    def test_a_line_question_written_without_an_answer_drawer_still_reads(self) -> None:
        text = ("* Lines 1–3 · Greet\n  :PROPERTIES:\n  :KIND: section\n  :SECTION_ID: s1\n  :LINES: 1-3\n  :END:\n"
                "  Greets.\n\n"
                "** Detail explanation\n  :PROPERTIES:\n  :KIND: detail\n  :END:\n"
                "  - 1\n    Starts greet.\n"
                "    Question about line 1 (asked 2026-11-22T10:01:00, aaaaaaaaaaaaaaaa): Why one?\n"
                "      Because line 1.\n"
                "  - 2\n    The docstring.\n")
        question = parse_document(text).sections[0].line_followups[0]
        self.assertEqual((question.line, question.question, question.answer), (1, "Why one?", "Because line 1."))

    def test_a_line_question_reads_back_under_its_line(self) -> None:
        doc = self._doc()
        self.assertEqual(parse_document(render_document(doc)), doc)
        self.assertEqual(parse_document(render_document(doc)).sections[0].line_followups[0].line, 1)

    def test_entries_after_a_line_question_are_still_read(self) -> None:
        doc = self._doc()
        parsed = parse_document(render_document(doc))
        self.assertEqual(parsed.sections[0].detail, doc.sections[0].detail)
        self.assertEqual(parsed.sections[0].followups, doc.sections[0].followups)

    def test_a_line_question_whose_line_has_no_item_is_kept_after_the_last_item(self) -> None:
        doc = self._doc()
        doc.sections[0].detail = [DetailLine(2, "The docstring.")]
        doc.sections[0].detail_fingerprint = ""
        text = render_document(doc)
        self.assertLess(text.index("  - 2\n"), text.index("Question about line 1 (asked"))
        parsed = parse_document(text)
        self.assertEqual(parsed.sections[0].detail, [DetailLine(2, "The docstring.")])
        self.assertEqual(parsed.sections[0].line_followups, doc.sections[0].line_followups)

    def test_a_detail_with_only_line_questions_is_still_written_and_read(self) -> None:
        doc = self._doc()
        doc.sections[0].detail = []
        doc.sections[0].detail_fingerprint = ""
        parsed = parse_document(render_document(doc))
        self.assertEqual(parsed.sections[0].detail, [])
        self.assertEqual(parsed.sections[0].line_followups, doc.sections[0].line_followups)


class DetailTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        base = Path(self._tmp.name).resolve()
        self.root = base / "project"
        self.root.mkdir()
        self.source = make_project(self.root)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def test_line_question_request_names_a_line_inside_its_target(self) -> None:
        req = parse_explain(explain_message(self.root, self.source, task="follow_up_line", target=(2, 3),
                                            explanation_key=KEY, question="Why?", line=2))
        self.assertEqual(req.task, "follow_up_line")
        self.assertEqual(req.line, 2)
        self.assertEqual(req.target, Target(2, 3))
        with self.assertRaises(BadRequest):
            parse_explain(explain_message(self.root, self.source, task="follow_up_line", target=(2, 3),
                                          explanation_key=KEY, question="Why?", line=5))
        with self.assertRaises(BadRequest):
            parse_explain(explain_message(self.root, self.source, task="follow_up_line", target=(2, 3),
                                          explanation_key=KEY, question="Why?"))

    def test_a_line_question_is_carried_over_only_while_its_line_is_the_same(self) -> None:
        made_from = ["a", "", "c"]
        old = Document(sections=[Section(
            id="s", source_start=1, source_end=3, title="", explanation="x",
            line_followups=[Question("Why c?", "Because.", "t", line=3,
                                     fingerprint=detail_fingerprint(made_from, 3, 3))])])

        def fresh() -> Document:
            return Document(sections=[Section(id="t", source_start=1, source_end=3, title="", explanation="new")])

        same = fresh()
        _carry_questions(old, same, ["a", "", "c"])
        self.assertEqual(same.sections[0].line_followups, old.sections[0].line_followups)
        for lines in (["a", "", "changed"],  # the line's code changed
                      ["a", "", ""],  # the line is blank now
                      ["a"]):  # the file got shorter
            dropped = fresh()
            _carry_questions(old, dropped, lines)
            self.assertEqual(dropped.sections[0].line_followups, [], lines)

    def test_section_detail_request_covers_only_its_own_lines_and_needs_the_key(self) -> None:
        req = parse_explain(explain_message(self.root, self.source, task="explain_detail_section", target=(2, 3),
                                            explanation_key=KEY))
        self.assertEqual(req.task, "explain_detail_section")
        self.assertEqual(req.target, Target(2, 3))
        with self.assertRaises(BadRequest):
            parse_explain(explain_message(self.root, self.source, task="explain_detail_section", target=(2, 3)))

    def test_detail_request_covers_the_whole_file_and_needs_the_key(self) -> None:
        req = parse_explain(explain_message(self.root, self.source, task="explain_detail", target=(2, 3),
                                            explanation_key=KEY))
        self.assertEqual(req.task, "explain_detail")
        self.assertEqual(req.target, Target(1, 7))  # the client's target is ignored
        self.assertEqual(req.explanation_key, KEY)
        with self.assertRaises(BadRequest):
            parse_explain(explain_message(self.root, self.source, task="explain_detail", target=(1, 1)))

    def test_detail_has_one_entry_per_code_line_and_no_code(self) -> None:
        lines = ["(defun a ())", "", "  ;; comment", "    (b)"]
        structured = {"lines": [
            {"line": 1, "explanation": "Defines   a.\n Nothing else."},
            {"line": 1, "explanation": "A second text for line 1 is ignored."},
            {"line": 2, "explanation": "Blank lines get no entry."},
            {"line": 3, "explanation": "A comment."},
            {"line": 4, "explanation": "   "},
            {"line": 9, "explanation": "Outside the group."},
            {"line": "3", "explanation": "Not an integer."},
        ]}
        self.assertEqual(normalize_detail(structured, start=1, end=4, lines=lines), [
            {"line": 1, "explanation": "Defines a. Nothing else."},
            {"line": 3, "explanation": "A comment."},
            {"line": 4, "explanation": NO_DETAIL_TEXT},
        ])

    def test_fingerprint_follows_the_numbers_and_the_code_of_the_lines_a_detail_covers(self) -> None:
        lines = ["a", "", "  c  "]
        base = detail_fingerprint(lines, 1, 3)
        self.assertEqual(detail_fingerprint(["a", "   ", "  c  "], 1, 3), base)  # blank lines are not covered
        self.assertNotEqual(detail_fingerprint(["a", "", "c"], 1, 3), base)  # the code changed
        self.assertNotEqual(detail_fingerprint(["", "a", "  c  "], 1, 3), base)  # the numbers moved
        self.assertNotEqual(detail_fingerprint(["a"], 1, 3), base)  # the file got shorter

    def test_detail_without_a_lines_list_is_invalid(self) -> None:
        with self.assertRaises(InvalidResponse):
            normalize_detail({"notes": []}, start=1, end=2, lines=["a", "b"])

    def test_groups_are_cut_into_equal_pieces_of_at_most_the_chunk_size(self) -> None:
        self.assertEqual(_split_range(1, 119, 40), [(1, 40), (41, 80), (81, 119)])
        self.assertEqual(_split_range(143, 183, 40), [(143, 163), (164, 183)])
        self.assertEqual(_split_range(5, 5, 40), [(5, 5)])
        for start, end in ((1, 1), (1, 40), (1, 41), (7, 300)):
            pieces = _split_range(start, end, 40)
            self.assertEqual(pieces[0][0], start)
            self.assertEqual(pieces[-1][1], end)
            for (_, last), (following, _) in zip(pieces, pieces[1:]):
                self.assertEqual(following, last + 1)
            self.assertTrue(all(last - first + 1 <= 40 for first, last in pieces))

    def test_groups_past_the_end_of_a_shortened_file_are_cut_short_or_skipped(self) -> None:
        doc = Document(sections=[
            Section(id="a", source_start=1, source_end=50, title="", explanation="x"),
            Section(id="b", source_start=52, source_end=70, title="", explanation="y"),
            Section(id="c", source_start=60, source_end=70, title="", explanation="z"),
        ])
        pieces = _detail_pieces(doc, 55)
        self.assertEqual([(p.group_start, p.group_end, p.start, p.end) for p in pieces],
                         [(1, 50, 1, 25), (1, 50, 26, 50), (52, 70, 52, 55)])

    def test_a_detail_is_carried_over_only_while_its_lines_and_code_are_the_same(self) -> None:
        made_from = ["a", "", "c"]
        old = Document(sections=[Section(id="s", source_start=1, source_end=3, title="", explanation="x",
                                         detail=[DetailLine(1, "A."), DetailLine(3, "C.")],
                                         detail_fingerprint=detail_fingerprint(made_from, 1, 3))])

        def fresh() -> Document:
            return Document(sections=[Section(id="t", source_start=1, source_end=3, title="", explanation="new")])

        same = fresh()
        _carry_details(old, same, ["a", "", "c"])
        self.assertEqual(same.sections[0].detail, old.sections[0].detail)
        self.assertEqual(same.sections[0].detail_fingerprint, old.sections[0].detail_fingerprint)
        for lines in (["a", "", "changed"],  # the code changed
                      ["a", "b", "c"],  # line 2 has code now, the detail lacks it
                      ["", "a", "c"],  # the lines moved
                      ["a"]):  # the file got shorter
            dropped = fresh()
            _carry_details(old, dropped, lines)
            self.assertEqual(dropped.sections[0].detail, [], lines)

    def test_a_detail_without_a_fingerprint_is_not_carried_over(self) -> None:
        old = Document(sections=[Section(id="s", source_start=1, source_end=1, title="", explanation="x",
                                         detail=[DetailLine(1, "A.")])])
        fresh = Document(sections=[Section(id="t", source_start=1, source_end=1, title="", explanation="new")])
        _carry_details(old, fresh, ["a"])
        self.assertEqual(fresh.sections[0].detail, [])


class FollowUpAnswerTests(unittest.TestCase):
    def test_answer_is_stripped_and_required(self) -> None:
        self.assertEqual(normalize_answer({"answer": "  Yes. \n"}), "Yes.")
        for bad in ({}, {"answer": ""}, {"answer": "   "}, {"answer": 3}):
            with self.subTest(bad=bad), self.assertRaises(InvalidResponse):
                normalize_answer(bad)


class SectionRefreshTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        base = Path(self._tmp.name).resolve()
        self.root = base / "project"
        self.root.mkdir()
        self.source = make_project(self.root)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def test_section_refresh_takes_its_lines_and_no_question(self) -> None:
        req = parse_explain(explain_message(self.root, self.source, task="explain_section", target=(2, 4),
                                            explanation_key=KEY))
        self.assertEqual(req.task, "explain_section")
        self.assertEqual(req.target, Target(2, 4))
        self.assertEqual(req.explanation_key, KEY)
        self.assertIsNone(req.question)

    def test_section_refresh_needs_the_explanation_key(self) -> None:
        with self.assertRaises(BadRequest):
            parse_explain(explain_message(self.root, self.source, task="explain_section", target=(2, 4)))

    def test_section_explanation_is_stripped_and_required(self) -> None:
        self.assertEqual(normalize_section_explanation({"explanation": "  Adds two numbers.\n"}),
                         "Adds two numbers.")
        for bad in ({}, {"explanation": ""}, {"explanation": "   "}, {"explanation": 3}):
            with self.subTest(bad=bad), self.assertRaises(InvalidResponse):
                normalize_section_explanation(bad)


class CacheTests(unittest.TestCase):
    PROJECT = "/home/me/dotfiles"
    BLOB = "a" * 40

    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.root = Path(self._tmp.name) / "cache"
        self.cache = ExplanationCache(self.root)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def _write(self, key: str, text: str, scope: str = "whole-file", file: str = "lisp/sample.el") -> Path:
        path = self.cache.location(self.PROJECT, file, scope, "English", key, self.BLOB)
        self.cache.put(path, text)
        return path

    def test_round_trip_finds_the_document_by_its_key(self) -> None:
        key = make_key({"a": 1})
        self.assertIsNone(self.cache.locate(self.PROJECT, "lisp/sample.el", key))
        text = f"#+TITLE: x\n#+KEY: {key}\n"
        path = self._write(key, text)
        self.assertEqual(self.cache.locate(self.PROJECT, "lisp/sample.el", key), (path, text))
        self.assertEqual(self.cache.count(), 1)
        self.assertEqual(path.suffix, ".org")

    def test_files_are_grouped_by_project_then_by_source_path(self) -> None:
        key = make_key({"a": 1})
        path = self.cache.location(self.PROJECT, "lisp/sample.el", "lines-1-3", "English", key, self.BLOB)
        rel = path.relative_to(self.root)
        self.assertEqual(rel.parts[0], project_folder(self.PROJECT))
        self.assertEqual(rel.parts[1:3], ("lisp", "sample.el"))
        self.assertEqual(rel.parts[3], self.BLOB)
        self.assertEqual(rel.name, f"lines-1-3-English-{key[:8]}.org")

    def test_each_content_of_a_file_has_its_own_folder(self) -> None:
        first = make_key({"blob": "1"})
        second = make_key({"blob": "2"})
        one = self.cache.location(self.PROJECT, "lisp/sample.el", "whole-file", "English", first, "1" * 40)
        two = self.cache.location(self.PROJECT, "lisp/sample.el", "whole-file", "English", second, "2" * 40)
        self.cache.put(one, f"#+KEY: {first}\n")
        self.cache.put(two, f"#+KEY: {second}\n")
        self.assertEqual(self.cache.locate(self.PROJECT, "lisp/sample.el", first), (one, f"#+KEY: {first}\n"))
        self.assertEqual(self.cache.locate(self.PROJECT, "lisp/sample.el", second), (two, f"#+KEY: {second}\n"))
        self.assertEqual(one.parent.name, "1" * 40)
        with self.assertRaises(ValueError):
            self.cache.explanation_folder(self.PROJECT, "lisp/sample.el", "not-a-blob")

    def test_projects_with_the_same_name_do_not_share_a_folder(self) -> None:
        self.assertNotEqual(project_folder("/a/dotfiles"), project_folder("/b/dotfiles"))
        self.assertTrue(project_folder("/a/My Project!").startswith("My-Project-"))

    def test_a_name_collision_is_not_a_match(self) -> None:
        key = make_key({"a": 1})
        # Same first eight characters, different key: the file name matches, the key does not.
        other = key[:8] + "0" * 56
        self._write(other, f"#+KEY: {other}\n")
        self.assertIsNone(self.cache.locate(self.PROJECT, "lisp/sample.el", key))

    def test_key_changes_with_any_input(self) -> None:
        base = {"snapshot_hash": "h", "task": "explain_file", "model": None}
        self.assertNotEqual(make_key(base), make_key({**base, "model": "sonnet"}))
        self.assertNotEqual(make_key(base), make_key({**base, "snapshot_hash": "h2"}))
        self.assertEqual(make_key(base), make_key(dict(reversed(list(base.items())))))

    def test_clear_removes_entries_and_the_folders_left_empty(self) -> None:
        for i in range(3):
            self._write(make_key({"i": i}), "x", file=f"lisp/f{i}.el")
        self.assertEqual(self.cache.clear(), 3)
        self.assertEqual(self.cache.count(), 0)
        self.assertEqual(list(self.root.iterdir()), [])

    def test_legacy_entries_are_never_read_and_are_cleared(self) -> None:
        key = make_key({"legacy": 1})
        old_folder = self.root / key[:2]
        old_folder.mkdir(parents=True)
        (old_folder / f"{key}.json").write_text(json.dumps({"schema": 1, "payload": {}}), encoding="utf-8")
        (old_folder / f"{key}.org").write_text(f"#+KEY: {key}\n", encoding="utf-8")
        self.assertIsNone(self.cache.locate(self.PROJECT, "lisp/sample.el", key))
        self.assertEqual(self.cache.clear(), 2)

    def test_keys_must_be_well_formed(self) -> None:
        with self.assertRaises(ValueError):
            self.cache.location(self.PROJECT, "lisp/sample.el", "whole-file", "English", "../../outside", self.BLOB)
        with self.assertRaises(ValueError):
            self.cache.locate(self.PROJECT, "lisp/sample.el", "../../outside")


class DiagramTests(unittest.TestCase):
    SOURCE = "sequenceDiagram\n    A->>B: hi\n"

    def _one(self, **fields):
        item = {"name": "checkout url", "title": "Sequence of checkoutUrl", "mermaid": self.SOURCE}
        item.update(fields)
        return normalize_diagrams({"diagrams": [item]})

    def test_a_valid_diagram_gets_a_safe_name_and_a_one_line_title(self) -> None:
        (diagram,) = self._one(title="  Sequence [of]\n checkoutUrl  ")
        self.assertEqual(diagram.name, "checkout-url")
        self.assertEqual(diagram.title, "Sequence of checkoutUrl")
        self.assertEqual(diagram.mermaid, self.SOURCE)
        self.assertEqual(diagram.file_name, "checkout-url.mmd")

    def test_a_code_fence_around_the_source_is_removed(self) -> None:
        (diagram,) = self._one(mermaid="```mermaid\n" + self.SOURCE + "```")
        self.assertEqual(diagram.mermaid, self.SOURCE)

    def test_a_directive_before_the_diagram_type_is_allowed(self) -> None:
        (diagram,) = self._one(mermaid="%%{init: {'theme': 'dark'}}%%\nflowchart TD\n  A --> B")
        self.assertTrue(diagram.mermaid.startswith("%%{init"))

    def test_text_that_is_not_mermaid_is_dropped(self) -> None:
        self.assertEqual(self._one(mermaid="Caller -> Service"), [])
        self.assertEqual(self._one(mermaid=""), [])
        self.assertEqual(self._one(mermaid="sequenceDiagram\n" + "A->>B: x\n" * 4000), [])

    def test_a_malformed_diagrams_field_gives_no_diagrams(self) -> None:
        self.assertEqual(normalize_diagrams({"diagrams": ["text", {"name": "x"}, None]}), [])
        self.assertEqual(normalize_diagrams({"diagrams": "nope"}), [])
        self.assertEqual(normalize_diagrams({}), [])

    def test_at_most_three_diagrams_are_kept(self) -> None:
        items = [{"name": f"d{number}", "title": f"D{number}", "mermaid": self.SOURCE} for number in range(5)]
        self.assertEqual([d.name for d in normalize_diagrams({"diagrams": items})], ["d0", "d1", "d2"])

    def test_the_name_falls_back_to_the_title_then_to_a_default(self) -> None:
        (diagram,) = self._one(name="", title="Flow of login")
        self.assertEqual(diagram.name, "Flow-of-login")
        (diagram,) = self._one(name="!!!", title="")
        self.assertEqual(diagram.name, "diagram")

    def test_a_name_cannot_hold_a_path(self) -> None:
        (diagram,) = self._one(name="../../etc/passwd")
        self.assertEqual(diagram.name, "etc-passwd")
        self.assertNotIn("/", diagram.file_name)

    def test_a_long_name_is_cut_to_forty_characters(self) -> None:
        (diagram,) = self._one(name="a" * 80)
        self.assertEqual(len(diagram.name), 40)

    def test_the_source_limit_is_checked_before_it_is_stored(self) -> None:
        self.assertLess(len(self.SOURCE), MAX_DIAGRAM_CHARS)

    def test_links_name_the_file_and_are_found_again(self) -> None:
        diagram = Diagram(name="checkout-url", title="Sequence", mermaid=self.SOURCE)
        self.assertEqual(link_line(diagram), "Diagram: [[file:checkout-url.mmd][Sequence]]")
        text = with_links("Answer.", [diagram])
        self.assertEqual(text, "Answer.\n\nDiagram: [[file:checkout-url.mmd][Sequence]]")
        self.assertEqual(linked_files(text), {"checkout-url.mmd"})
        self.assertEqual(with_links("Answer.", []), "Answer.")

    def test_only_links_to_diagram_files_are_found(self) -> None:
        text = "[[file:notes.org][notes]] [[file:a.mmd]] [[https://x.y][x]] [[file:../b.mmd][b]] [[file:c.mmd][c]]"
        self.assertEqual(linked_files(text), {"a.mmd", "c.mmd"})

    def test_the_follow_up_schema_asks_for_answer_and_diagrams(self) -> None:
        self.assertEqual(FOLLOW_UP_SCHEMA["required"], ["answer", "diagrams"])

    def _link_item(self, **fields):
        item = {"element": "Caller", "file": "lisp/sample.el", "line": 1, "symbol": "greet", "number": 1}
        item.update(fields)
        return item

    def _linked(self, links, source=None):
        source = source or "sequenceDiagram\n    participant Caller as [1] Caller\n    Caller->>Service: checkoutUrl()\n"
        item = {"name": "flow", "title": "Flow", "mermaid": source, "links": links}
        return normalize_diagrams({"diagrams": [item]})

    def test_a_code_link_is_kept_and_written_as_a_jump_comment(self) -> None:
        (diagram,) = self._linked([self._link_item()])
        self.assertEqual(diagram.links,
                         (Link(element="Caller", file="lisp/sample.el", line=1, symbol="greet", number=1),))
        self.assertEqual(diagram.file_text,
                         diagram.mermaid
                         + '%% jump {"element":"Caller","file":"lisp/sample.el","line":1,"number":1}\n')

    def test_a_link_is_numbered_on_the_line_of_its_element(self) -> None:
        source = "sequenceDiagram\n    participant Caller\n    Caller->>Service: [2] checkoutUrl()\n"
        kept = self._linked([self._link_item(number=1),
                             self._link_item(element="checkoutUrl()", number=2)], source=source)[0].links
        self.assertEqual([link.element for link in kept], ["checkoutUrl()"])

    def test_a_number_belongs_to_one_link_in_a_diagram(self) -> None:
        source = "sequenceDiagram\n    A->>B: [1] first\n    B->>A: [1] second\n"
        kept = self._linked([self._link_item(element="first", number=1),
                             self._link_item(element="second", number=1, line=2)], source=source)[0].links
        self.assertEqual([link.element for link in kept], ["first"])

    def test_a_number_is_between_one_and_ninety_nine(self) -> None:
        source = "sequenceDiagram\n    A->>B: [99] x\n"
        for number in (0, 100, True, "1"):
            (diagram,) = self._linked([self._link_item(element="x", number=number)], source=source)
            self.assertEqual(diagram.links, (), number)
        (diagram,) = self._linked([self._link_item(element="x", number=99)], source=source)
        self.assertEqual(len(diagram.links), 1)

    def test_a_link_to_an_element_the_diagram_does_not_have_is_dropped(self) -> None:
        (diagram,) = self._linked([self._link_item(element="Gateway")])
        self.assertEqual(diagram.links, ())

    def test_an_identifier_element_must_be_a_whole_word_in_the_diagram(self) -> None:
        source = 'flowchart TD\n    Apple["[1] Apple"] --> B["[2] B"]\n'
        (diagram,) = self._linked([self._link_item(element="A", number=1)], source=source)
        self.assertEqual(diagram.links, ())
        (diagram,) = self._linked([self._link_item(element="B", number=2)], source=source)
        self.assertEqual(len(diagram.links), 1)

    def test_a_link_needs_a_file_a_line_and_a_symbol(self) -> None:
        bad = [
            self._link_item(line=0),
            self._link_item(line="3"),
            self._link_item(line=True),
            self._link_item(file=""),
            self._link_item(symbol=""),
            self._link_item(symbol="x" * 81),
            "not a link",
        ]
        (diagram,) = self._linked(bad)
        self.assertEqual(diagram.links, ())

    def test_at_most_thirty_code_links_are_kept(self) -> None:
        lines = "".join(f"    A->>B: [{number}] Caller\n" for number in range(1, 41))
        items = [self._link_item(number=number) for number in range(1, 41)]
        (diagram,) = self._linked(items, source="sequenceDiagram\n" + lines)
        self.assertEqual(len(diagram.links), MAX_LINKS)

    def test_a_semicolon_in_a_label_is_written_as_an_entity_code(self) -> None:
        # Mermaid reads a semicolon as the end of a statement, so the file must not have one there.
        source = ("sequenceDiagram\n    participant P as Proxy\n"
                  "    Note over P: Terminates TLS locally; no upstream call\n")
        (diagram,) = normalize_diagrams({"diagrams": [{"name": "x", "title": "X", "mermaid": source}]})
        self.assertEqual(diagram.file_text,
                         "sequenceDiagram\n    participant P as Proxy\n"
                         "    Note over P: Terminates TLS locally#59; no upstream call\n")
        self.assertIn("locally; no", diagram.mermaid, "the source itself is not changed")

    def test_a_semicolon_in_a_jump_comment_is_left_alone(self) -> None:
        source = "sequenceDiagram\n    A->>B: [1] first; second\n"
        (diagram,) = self._linked([self._link_item(element="first; second", symbol="go", number=1)],
                                  source=source)
        self.assertIn("A->>B: [1] first#59; second\n", diagram.file_text)
        self.assertIn('%% jump {"element":"first; second"', diagram.file_text)

    def test_an_entity_code_that_is_already_there_is_not_escaped_again(self) -> None:
        # A label that already holds #59; must not become #59#59;, which Mermaid draws wrongly.
        source = "sequenceDiagram\n    Note over P: a#59; b; c\n"
        (diagram,) = normalize_diagrams({"diagrams": [{"name": "x", "title": "X", "mermaid": source}]})
        self.assertEqual(diagram.file_text, "sequenceDiagram\n    Note over P: a#59; b#59; c\n")

    def test_a_named_entity_keeps_its_semicolon_and_a_plain_one_is_escaped(self) -> None:
        # #quot; draws a quote only while its semicolon stays. The label's own ";" is still escaped.
        source = 'sequenceDiagram\n    Note over P: say #quot;hi#quot; then; go\n'
        (diagram,) = normalize_diagrams({"diagrams": [{"name": "x", "title": "X", "mermaid": source}]})
        self.assertEqual(diagram.file_text,
                         'sequenceDiagram\n    Note over P: say #quot;hi#quot; then#59; go\n')

    def test_a_colour_in_a_style_line_keeps_its_semicolon(self) -> None:
        # Mermaid reads "#fff;" as the end of the style statement, so escaping it would break the colour.
        source = "flowchart TD\n    A --> B\n    style A fill:#fff;\n"
        (diagram,) = normalize_diagrams({"diagrams": [{"name": "x", "title": "X", "mermaid": source}]})
        self.assertEqual(diagram.file_text, RENDERER_LINE + "\n" + source)

    def test_an_entity_code_escaped_by_an_earlier_version_is_written_back(self) -> None:
        # An earlier version turned #quot; into #quot#59;, which Mermaid draws as the literal text.
        source = 'sequenceDiagram\n    Note over P: say #quot#59;hi#quot#59;\n'
        (diagram,) = normalize_diagrams({"diagrams": [{"name": "x", "title": "X", "mermaid": source}]})
        self.assertEqual(diagram.file_text, 'sequenceDiagram\n    Note over P: say #quot;hi#quot;\n')

    def test_a_diagram_without_links_is_written_as_its_mermaid_text(self) -> None:
        (diagram,) = self._linked([])
        self.assertEqual(diagram.file_text, diagram.mermaid)
        self.assertNotIn("%% jump", diagram.file_text)

    def test_a_flowchart_file_starts_with_the_elk_renderer_line(self) -> None:
        # ELK keeps arrow labels apart, where Mermaid's default layout can draw them on top of each other.
        source = 'flowchart LR\n    A["[1] Caller"] -->|"1. Starts the run"| B["Service"]\n'
        (diagram,) = normalize_diagrams({"diagrams": [{"name": "x", "title": "X", "mermaid": source}]})
        self.assertEqual(diagram.file_text, RENDERER_LINE + "\n" + diagram.mermaid)
        self.assertNotIn("%%{init", diagram.mermaid, "the source the model wrote is not changed")

    def test_a_graph_file_also_starts_with_the_elk_renderer_line(self) -> None:
        source = "graph TD\n    A --> B\n"
        (diagram,) = normalize_diagrams({"diagrams": [{"name": "x", "title": "X", "mermaid": source}]})
        self.assertEqual(diagram.file_text, RENDERER_LINE + "\n" + diagram.mermaid)

    def test_a_flowchart_that_names_its_own_renderer_keeps_it(self) -> None:
        source = '%%{init: {"flowchart": {"defaultRenderer": "dagre-d3"}}}%%\nflowchart LR\n    A --> B\n'
        (diagram,) = normalize_diagrams({"diagrams": [{"name": "x", "title": "X", "mermaid": source}]})
        self.assertEqual(diagram.file_text, diagram.mermaid)

    def test_the_renderer_line_is_not_read_back_as_part_of_the_source(self) -> None:
        (diagram,) = normalize_diagrams({"diagrams": [{"name": "x", "title": "X",
                                                       "mermaid": "flowchart LR\n    A --> B\n"}]})
        source, links = read_jump_links(diagram.file_text)
        self.assertEqual(source, "flowchart LR\n    A --> B")
        self.assertEqual(links, ())


    def _controller_diagram(self, return_label, extra_links=()):
        source = (
            "sequenceDiagram\n"
            "    participant Front as Front end\n"
            "    participant Ctrl as [1] UkPayRunAutomatedPaymentsController\n"
            "    participant Svc as [2] UkAutomatedPaymentsService\n"
            "    Front->>Ctrl: POST automated-payments/submit\n"
            "    Ctrl->>Svc: [4] SubmitAsync(payRunId)\n"
            f"    Svc-->>Ctrl: {return_label}\n"
        )
        links = [
            {"element": "UkPayRunAutomatedPaymentsController", "file": "Ctrl.cs", "line": 26,
             "symbol": "UkPayRunAutomatedPaymentsController", "number": 1},
            {"element": "UkAutomatedPaymentsService", "file": "Svc.cs", "line": 24,
             "symbol": "UkAutomatedPaymentsService", "number": 2},
            {"element": "SubmitAsync(payRunId)", "file": "Ctrl.cs", "line": 121,
             "symbol": "SubmitAsync", "number": 4},
            *extra_links,
        ]
        (diagram,) = normalize_diagrams({"diagrams": [{"name": "submit", "title": "Submit",
                                                       "mermaid": source, "links": links}]})
        return diagram

    def test_a_return_arrow_with_its_own_link_shares_the_number_of_the_call_line(self) -> None:
        return_link = {"element": "CheckoutUrl", "file": "Ctrl.cs", "line": 121,
                       "symbol": "SubmitAsync", "number": 4}
        diagram = complete_links(self._controller_diagram("[4] CheckoutUrl", [return_link]))
        self.assertEqual([link for link in diagram.links if link.element == "CheckoutUrl"],
                         [Link(element="CheckoutUrl", file="Ctrl.cs", line=121, symbol="SubmitAsync", number=4)])
        self.assertIn("Svc-->>Ctrl: [4] CheckoutUrl", diagram.mermaid)

    def test_an_arrow_without_a_link_points_at_the_line_of_the_class_it_goes_into(self) -> None:
        diagram = complete_links(self._controller_diagram("CheckoutUrl"))
        self.assertEqual([link for link in diagram.links if link.element == "CheckoutUrl"],
                         [Link(element="CheckoutUrl", file="Ctrl.cs", line=26,
                               symbol="UkPayRunAutomatedPaymentsController", number=1, approximate=True)])
        self.assertIn("Svc-->>Ctrl: [1] CheckoutUrl", diagram.mermaid)
        self.assertIn("Front->>Ctrl: [1] POST automated-payments/submit", diagram.mermaid)
        self.assertIn('"approximate":true', diagram.file_text)

    def test_a_number_that_no_link_uses_is_taken_off_its_label(self) -> None:
        source = "sequenceDiagram\n    participant Caller as [7] Caller\n    Caller->>Service: [8] checkoutUrl()\n"
        (diagram,) = normalize_diagrams({"diagrams": [{"name": "x", "title": "X", "mermaid": source,
                                                       "links": []}]})
        self.assertEqual(complete_links(diagram).mermaid,
                         "sequenceDiagram\n    participant Caller as Caller\n    Caller->>Service: checkoutUrl()\n")

    def test_a_number_names_one_place_in_the_code(self) -> None:
        source = "sequenceDiagram\n    A->>B: [4] first\n    B->>A: [4] second\n"
        kept = normalize_diagrams({"diagrams": [{"name": "x", "title": "X", "mermaid": source, "links": [
            {"element": "first", "file": "a.cs", "line": 10, "symbol": "first", "number": 4},
            {"element": "second", "file": "b.cs", "line": 20, "symbol": "second", "number": 4},
        ]}]})[0].links
        self.assertEqual([link.element for link in kept], ["first"])

    def test_an_element_is_stored_without_its_number(self) -> None:
        source = "sequenceDiagram\n    A->>B: [4] SubmitAsync(x)\n"
        (diagram,) = self._linked([self._link_item(element="[4] SubmitAsync(x)", number=4, symbol="SubmitAsync")],
                                  source=source)
        self.assertEqual(diagram.links[0].element, "SubmitAsync(x)")


class FlowDiagramTests(unittest.TestCase):
    """The flow of a change: its steps run in order, and it numbers and links a changed file."""

    CHANGED = frozenset({"lisp/sample.el"})
    SEQUENCE = "sequenceDiagram\n    participant Caller as [1] sample.el\n    Caller->>Service: run()\n"
    FLOW = 'flowchart LR\n    A["[1] sample.el"] -->|"1. Starts the run"| B["Service"]\n'
    SEQUENCE_LINK = Link(element="Caller", file="lisp/sample.el", line=1, symbol="", number=1)
    FLOW_LINK = Link(element="A", file="lisp/sample.el", line=1, symbol="", number=1)

    def test_a_sequence_gets_autonumber_after_its_header_once(self) -> None:
        diagram = Diagram(name="flow", title="Flow", mermaid=self.SEQUENCE)
        numbered = with_autonumber(diagram)
        self.assertEqual(numbered.mermaid.split("\n")[:3],
                         ["sequenceDiagram", "    autonumber", "    participant Caller as [1] sample.el"])
        self.assertEqual(with_autonumber(numbered), numbered)

    def test_a_flowchart_is_left_as_it_is_by_autonumber(self) -> None:
        diagram = Diagram(name="flow", title="Flow", mermaid=self.FLOW)
        self.assertIs(with_autonumber(diagram), diagram)

    def test_a_flow_that_links_a_changed_file_and_has_its_steps_is_right(self) -> None:
        sequence = Diagram(name="flow", title="Flow", mermaid=self.SEQUENCE, links=(self.SEQUENCE_LINK,))
        flowchart = Diagram(name="flow", title="Flow", mermaid=self.FLOW, links=(self.FLOW_LINK,))
        self.assertIsNone(flow_problem(sequence, self.CHANGED))
        self.assertIsNone(flow_problem(flowchart, self.CHANGED))

    def test_a_flow_must_number_and_link_a_changed_file(self) -> None:
        diagram = Diagram(name="flow", title="Flow", mermaid=self.SEQUENCE)
        self.assertEqual(flow_problem(diagram, self.CHANGED), "no changed file is numbered and linked in it")

    def test_an_arrow_without_its_step_number_breaks_the_rules(self) -> None:
        source = 'flowchart LR\n    A["[1] sample.el"] --> B["Service"]\n'
        diagram = Diagram(name="flow", title="Flow", mermaid=source, links=(self.FLOW_LINK,))
        self.assertIn("step number", flow_problem(diagram, self.CHANGED))

    def test_a_flowchart_without_arrows_and_a_sequence_without_messages_break_the_rules(self) -> None:
        boxes = Diagram(name="flow", title="Flow", mermaid='flowchart LR\n    A["[1] sample.el"]\n',
                        links=(self.FLOW_LINK,))
        self.assertEqual(flow_problem(boxes, self.CHANGED), "it has no arrows between its boxes")
        bare = Diagram(name="flow", title="Flow", mermaid='sequenceDiagram\n    participant Caller as [1] sample.el\n',
                       links=(self.SEQUENCE_LINK,))
        self.assertEqual(flow_problem(bare, self.CHANGED), "it has no messages between its participants")

    def test_a_diagram_that_is_not_a_flow_type_breaks_the_rules(self) -> None:
        pie = Diagram(name="flow", title="Flow", mermaid='pie\n    "a" : 1\n', links=(self.FLOW_LINK,))
        self.assertEqual(flow_problem(pie, self.CHANGED), "it is not a sequence diagram or a flowchart")

    def test_nothing_is_checked_when_no_file_is_listed(self) -> None:
        self.assertIsNone(_flow_problem_of([], frozenset(), required=True))
        self.assertIsNone(_flow_problem_of([], self.CHANGED, required=False))
        self.assertEqual(_flow_problem_of([], self.CHANGED, required=True), "the answer had no flow diagram")


class LinkRepairTests(unittest.TestCase):
    """The links of a changed diagram: read back, numbered on their boxes, carried over, and checked for gaps."""

    OLD = (
        'flowchart LR\n    D["[1] PayRunDetails/index.tsx"] --> C["[2] useController.ts"]\n'
        '%% jump {"element":"D","file":"app/PayRunDetails/index.tsx","line":1,"number":1}\n'
        '%% jump {"element":"C","file":"app/useController.ts","line":1,"number":2}\n'
    )

    def test_the_jump_lines_are_read_back_as_links(self) -> None:
        source, links = read_jump_links(self.OLD)
        self.assertEqual(source, 'flowchart LR\n    D["[1] PayRunDetails/index.tsx"] --> C["[2] useController.ts"]')
        self.assertEqual(links, (Link("D", "app/PayRunDetails/index.tsx", 1, "", 1),
                                 Link("C", "app/useController.ts", 1, "", 2)))

    def test_a_link_that_does_not_read_as_a_link_is_skipped(self) -> None:
        _source, links = read_jump_links('flowchart LR\n%% jump {"element":"D","file":"a.ts","line":"x","number":1}\n')
        self.assertEqual(links, ())

    def test_a_link_number_goes_on_its_box_when_the_box_has_none(self) -> None:
        structured = {"diagrams": [{
            "name": "flow", "title": "Flow",
            "mermaid": 'flowchart LR\n    D["PayRunDetails/index.tsx"] --> E["[2] other.ts"]\n',
            "links": [{"element": "D", "file": "app/PayRunDetails/index.tsx", "line": 1, "symbol": "", "number": 1},
                      {"element": "E", "file": "app/other.ts", "line": 1, "symbol": "", "number": 3}],
        }]}
        numbered = number_unlabelled_links(structured)["diagrams"][0]["mermaid"]
        self.assertIn('D["[1] PayRunDetails/index.tsx"]', numbered)
        # A box that has a number keeps it, even when the link gave another.
        self.assertIn('E["[2] other.ts"]', numbered)

    def test_a_number_that_another_box_has_is_not_given_again(self) -> None:
        structured = {"diagrams": [{
            "name": "flow", "title": "Flow", "mermaid": 'flowchart LR\n    F["[1] x.ts"] --> D["PayRunDetails/index.tsx"]\n',
            "links": [{"element": "D", "file": "app/PayRunDetails/index.tsx", "line": 1, "symbol": "", "number": 1}],
        }]}
        self.assertNotIn('D["[1]', number_unlabelled_links(structured)["diagrams"][0]["mermaid"])

    def test_a_number_is_written_on_a_box_or_taken_off_it(self) -> None:
        self.assertEqual(set_number('flowchart LR\n    A[plain text] --> B\n', "A", 3),
                         'flowchart LR\n    A["[3] plain text"] --> B\n')
        self.assertEqual(set_number('flowchart LR\n    A["[2] x"] --> B\n', "A", None),
                         'flowchart LR\n    A["x"] --> B\n')
        self.assertEqual(set_number("sequenceDiagram\n    participant Caller\n", "Caller", 1),
                         "sequenceDiagram\n    participant Caller as [1] Caller\n")
        self.assertEqual(set_number("sequenceDiagram\n    participant Caller as [1] sample.el\n", "Caller", None),
                         "sequenceDiagram\n    participant Caller as sample.el\n")

    def test_a_box_that_keeps_its_label_keeps_its_link_and_number(self) -> None:
        diagram = Diagram(name="flow", title="Flow",
                          mermaid='flowchart LR\n    D["PayRunDetails/index.tsx"] --> X["Renamed.ts"]\n')
        carried = carry_links(diagram, read_jump_links(self.OLD))
        self.assertEqual(carried.links, (Link("D", "app/PayRunDetails/index.tsx", 1, "", 1),))
        self.assertIn('D["[1] PayRunDetails/index.tsx"]', carried.mermaid)
        self.assertIn('X["Renamed.ts"]', carried.mermaid)

    def test_a_box_whose_label_changed_is_not_carried(self) -> None:
        diagram = Diagram(name="flow", title="Flow", mermaid='flowchart LR\n    D["Other label"]\n')
        self.assertEqual(carry_links(diagram, read_jump_links(self.OLD)).links, ())

    def test_a_carried_link_takes_a_free_number_when_another_place_has_its_number(self) -> None:
        taken = Link("E", "app/other.ts", 4, "", 1)
        diagram = Diagram(name="flow", title="Flow", links=(taken,),
                          mermaid='flowchart LR\n    E["[1] other.ts"] --> D["PayRunDetails/index.tsx"]\n')
        carried = carry_links(diagram, read_jump_links(self.OLD))
        self.assertIn(Link("D", "app/PayRunDetails/index.tsx", 1, "", 2), carried.links)
        self.assertIn('D["[2] PayRunDetails/index.tsx"]', carried.mermaid)

    def test_a_box_without_a_link_loses_its_number(self) -> None:
        diagram = Diagram(name="flow", title="Flow", mermaid='flowchart LR\n    F["[5] other.ts"] --> G["[1] x.ts"]\n')
        carried = carry_links(diagram, ("", ()))
        self.assertEqual(carried.links, ())
        self.assertEqual(carried.mermaid, 'flowchart LR\n    F["other.ts"] --> G["x.ts"]\n')

    def test_a_box_that_names_a_file_and_has_no_link_is_reported(self) -> None:
        diagram = Diagram(name="flow", title="Flow",
                          mermaid='flowchart LR\n    D["PayRunDetails/index.tsx"] --> K["KeyPay API"]\n')
        self.assertEqual(unlinked_file_labels(diagram), ["PayRunDetails/index.tsx"])

    def test_a_link_that_the_diagram_does_not_keep_is_reported(self) -> None:
        structured = {"diagrams": [{
            "name": "flow", "title": "Flow",
            "mermaid": "sequenceDiagram\n    participant Caller as [1] Caller\n"
                       "    participant Service as [2] Service\n    Caller->>Service: run()\n",
            "links": [{"element": "Caller", "file": "lisp/sample.el", "line": 1, "symbol": "greet", "number": 1},
                      {"element": "Service", "file": "lisp/sample.el", "line": 1, "symbol": "nosuch", "number": 2}],
        }]}
        kept = Diagram(name="flow", title="Flow", links=(Link("Caller", "lisp/sample.el", 1, "greet", 1),),
                       mermaid=structured["diagrams"][0]["mermaid"])
        self.assertEqual(dropped_link_elements(structured, kept), ["Service"])


class DiagramCacheTests(unittest.TestCase):
    PROJECT = "/home/me/dotfiles"
    FILE = "lisp/sample.el"

    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.root = Path(self._tmp.name) / "cache"
        self.cache = ExplanationCache(self.root)
        self.folder = self.cache.explanation_folder(self.PROJECT, self.FILE, "c" * 40)
        self.folder.mkdir(parents=True)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def test_diagrams_sit_in_the_folder_of_the_explanations(self) -> None:
        key = "a" * 64
        location = self.cache.location(self.PROJECT, self.FILE, "whole-file", "English", key, "c" * 40)
        self.assertEqual(self.folder, location.parent)

    def test_a_name_in_use_gets_the_next_free_number(self) -> None:
        (self.folder / "flow.mmd").write_text("x", encoding="utf-8")
        self.assertEqual(self.cache.free_name_in(self.folder, "flow"), "flow-2")
        (self.folder / "flow-2.mmd").write_text("x", encoding="utf-8")
        self.assertEqual(self.cache.free_name_in(self.folder, "flow"), "flow-3")
        self.assertEqual(self.cache.free_name_in(self.folder, "other"), "other")

    def test_removing_a_diagram_leaves_other_files_alone(self) -> None:
        (self.folder / "a.mmd").write_text("x", encoding="utf-8")
        (self.folder / "keep.txt").write_text("x", encoding="utf-8")
        self.cache.remove_diagram_in(self.folder, "a.mmd")
        self.cache.remove_diagram_in(self.folder, "../keep.txt")
        self.cache.remove_diagram_in(self.folder, "keep.txt")
        self.assertFalse((self.folder / "a.mmd").exists())
        self.assertTrue((self.folder / "keep.txt").exists())

    def test_clearing_the_cache_removes_diagrams_with_the_explanations(self) -> None:
        location = self.cache.location(self.PROJECT, self.FILE, "whole-file", "English", "b" * 64, "c" * 40)
        self.cache.put(location, "#+KEY: " + "b" * 64 + "\n")
        (self.folder / "flow.mmd").write_text("sequenceDiagram\n", encoding="utf-8")
        self.assertEqual(self.cache.clear(), 2)
        self.assertFalse(location.exists())
        self.assertFalse((self.folder / "flow.mmd").exists())


class UiLabelTests(unittest.TestCase):
    """An arrow into or out of a screen says what the reader sees, and the text is in the project."""

    SCREEN = 'flowchart LR\n    D["ProcessPayments.tsx"] -->|"{label}"| A["[1] sample.el"]\n'

    def _diagram(self, label: str, links: tuple[Link, ...] = ()) -> Diagram:
        return Diagram(name="flow", title="Flow", mermaid=self.SCREEN.format(label=label), links=links)

    def _found(self, present: set[str]):
        return lambda text: text in present

    def test_an_arrow_out_of_a_screen_names_its_button_in_quotes(self) -> None:
        diagram = self._diagram('1. Starts (button #quot;Automated payment#quot;)')
        self.assertIsNone(ui_label_problem(diagram, self._found({"Automated payment"})))

    def test_an_arrow_out_of_a_screen_without_a_control_is_a_problem(self) -> None:
        problem = ui_label_problem(self._diagram("1. Starts the payment setup"), self._found(set()))
        self.assertEqual(problem, 'the arrow "1. Starts the payment setup" names no button, dialog or page in quotes')

    def test_a_page_load_or_no_button_needs_no_quoted_text(self) -> None:
        self.assertIsNone(ui_label_problem(self._diagram("1. On page load, load payroll"), self._found(set())))
        self.assertIsNone(ui_label_problem(self._diagram("1. Submits (no button)"), self._found(set())))

    def test_an_arrow_between_plain_boxes_is_not_checked(self) -> None:
        diagram = Diagram(name="flow", title="Flow",
                          mermaid='flowchart LR\n    A["[1] sample.el"] -->|"1. Calls"| B["Service"]\n')
        self.assertIsNone(ui_label_problem(diagram, self._found(set())))

    def test_a_box_linked_to_a_screen_file_is_a_screen_too(self) -> None:
        diagram = Diagram(name="flow", title="Flow",
                          mermaid='flowchart LR\n    P["[2] Panel"] -->|"1. Shows the panel"| B["Service"]\n',
                          links=(Link(element="P", file="ui/Panel.tsx", line=1, symbol="Panel", number=2),))
        self.assertIn("names no button", ui_label_problem(diagram, self._found(set())))

    def test_a_quoted_text_the_project_does_not_hold_is_a_problem(self) -> None:
        diagram = self._diagram('1. Starts (button "Nonexistent button")')
        self.assertEqual(ui_label_problem(diagram, self._found(set())),
                         'the text "Nonexistent button" does not appear in the project')
        self.assertIsNone(ui_label_problem(diagram, lambda text: None), "an unsearchable project is not a fault")

    def test_a_sequence_message_out_of_a_screen_is_checked(self) -> None:
        diagram = Diagram(name="flow", title="Flow", mermaid=(
            "sequenceDiagram\n    participant Page as PayRunDetails/index.tsx\n    participant Panel\n"
            '    Page->>Panel: 1. Starts (button "Automated payment")\n'))
        self.assertIsNone(ui_label_problem(diagram, self._found({"Automated payment"})))
        bare = Diagram(name="flow", title="Flow", mermaid=(
            "sequenceDiagram\n    participant Page as PayRunDetails/index.tsx\n    participant Panel\n"
            "    Page->>Panel: 1. Starts\n"))
        self.assertIn("names no button", ui_label_problem(bare, self._found(set())))

    def test_straight_quotes_in_a_flowchart_label_are_escaped(self) -> None:
        source = ('flowchart LR\n%% a comment with "quotes"\n'
                  '    A["[1] sample.el"] -->|"1. Starts (button "Save")"| B["Service"]\n'
                  "    Caller->>Service: keeps \"these\"\n")
        escaped = escape_arrow_quotes(source)
        self.assertIn('-->|"1. Starts (button #quot;Save#quot;)"| B', escaped)
        self.assertIn('%% a comment with "quotes"', escaped, "a comment is returned as it was")
        self.assertIn('Caller->>Service: keeps "these"', escaped, "a sequence message is returned as it was")

    def test_two_quoted_labels_on_one_line_are_each_kept(self) -> None:
        source = 'flowchart LR\n    A -->|"1. One (say "x")"| B -->|"2. Two"| C\n'
        self.assertIn('A -->|"1. One (say #quot;x#quot;)"| B -->|"2. Two"| C', escape_arrow_quotes(source))

    def test_a_label_with_a_bracket_or_an_at_sign_is_written_in_quotes(self) -> None:
        source = ('flowchart LR\n%% a comment with [brackets]\n'
                  '    S -->|13. Submit with the supplied return URL| C\n'
                  '    L e13@-->|14. [13] Submit through the alternate entry point| C\n'
                  '    C -->|"15. Already quoted [x]"| R\n'
                  '    A -->|say "hi" (now)| B\n'
                  '    D -->|"1. Starts (button "Save")"| E\n')
        quoted = quote_arrow_labels(source)
        self.assertIn('    D -->|"1. Starts (button #quot;Save#quot;)"| E', quoted,
                      "a quote inside a quoted label is written as #quot; and the label is quoted again")
        self.assertIn("    S -->|13. Submit with the supplied return URL| C", quoted, "a plain label is kept")
        self.assertIn('    L e13@-->|"14. [13] Submit through the alternate entry point"| C', quoted)
        self.assertIn('    C -->|"15. Already quoted [x]"| R', quoted, "a label already in quotes is kept")
        self.assertIn('    A -->|"say #quot;hi#quot; (now)"| B', quoted)
        self.assertIn("%% a comment with [brackets]", quoted, "a comment is returned as it was")

    def test_a_sequence_diagram_and_its_labels_are_returned_as_they_are(self) -> None:
        sequence = "sequenceDiagram\n    A->>B: 1. Starts |[x]| now\n"
        self.assertEqual(quote_arrow_labels(sequence), sequence)

    def test_a_diagram_file_has_its_labels_quoted_and_its_semicolons_escaped(self) -> None:
        diagram = Diagram(name="flow", title="Flow", mermaid="flowchart LR\n    A -->|1. [2] one; two| B\n")
        self.assertIn('    A -->|"1. [2] one#59; two"| B', diagram.file_text)
        self.assertIn("flowchart LR\n", diagram.file_text)

    def test_a_ready_flow_has_escaped_labels_and_a_screen_check_reads_them(self) -> None:
        raw = Diagram(name="flow", title="Flow", mermaid=self.SCREEN.format(
            label='1. Starts (button "Automated payment")'))
        ready = ready_for_flow(raw)
        self.assertIn("#quot;Automated payment#quot;", ready.mermaid)
        self.assertIsNone(ui_label_problem(ready, self._found({"Automated payment"})))


class ProjectTextTests(unittest.TestCase):
    """The project search: a tracked file of a git repository, or any file of another folder."""

    def test_a_text_in_a_folder_that_is_not_a_repository_is_found_in_its_files(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / "screen").mkdir()
            (Path(tmp) / "screen" / "Panel.tsx").write_text("<Button>Automated payment</Button>\n", encoding="utf-8")
            (Path(tmp) / "node_modules").mkdir()
            (Path(tmp) / "node_modules" / "lib.js").write_text("Hidden text\n", encoding="utf-8")
            self.assertTrue(project_text.contains(tmp, "Automated payment"))
            self.assertFalse(project_text.contains(tmp, "Nonexistent button"))
            self.assertFalse(project_text.contains(tmp, "Hidden text"), "node_modules is not read")

    def test_a_text_in_a_git_repository_is_found_in_its_tracked_files(self) -> None:
        import subprocess

        with tempfile.TemporaryDirectory() as tmp:
            subprocess.run(["git", "-C", tmp, "init", "-q"], check=True)
            (Path(tmp) / "Panel.tsx").write_text("<Button>Automated payment</Button>\n", encoding="utf-8")
            subprocess.run(["git", "-C", tmp, "add", "Panel.tsx"], check=True)
            self.assertTrue(project_text.contains(tmp, "Automated payment"))
            self.assertFalse(project_text.contains(tmp, "Nonexistent button"))

    def test_an_empty_text_or_a_missing_folder_cannot_be_checked(self) -> None:
        self.assertIsNone(project_text.contains("/no/such/folder/for/tests", "text"))
        self.assertIsNone(project_text.contains("/no/such/folder/for/tests", ""))


if __name__ == "__main__":
    unittest.main()
