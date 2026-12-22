"""The Changed files list: how the explanation stores it, and how git finds the files.

The git tests make real repositories in temporary folders, so they need git on the PATH.
"""

from __future__ import annotations

import subprocess
import tempfile
import unittest
from pathlib import Path

from engine.changed_files import ChangedFiles, changed_files, default_branch
from engine.models.request import (
    BadRequest,
    CHANGED_FILES_TASK,
    CHANGED_QUESTION_TASK,
    DELETE_CHANGED_ANSWER_TASK,
    parse_explain,
)
from engine.diagrams import normalize_diagrams
from engine.org import ChangedAnswer, Document, parse, render
from engine.prompts import build_user_prompt, flow_rules
from tests.helpers import explain_message, make_project

KEY = "a" * 64


def _git(root: Path, *args: str) -> None:
    subprocess.run(["git", "-C", str(root), "-c", "user.name=Test", "-c", "user.email=test@example.com",
                    "-c", "commit.gpgsign=false", *args], check=True, capture_output=True)


def _commit(root: Path, path: str, text: str = "x\n") -> None:
    target = root / path
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text(text, encoding="utf-8")
    _git(root, "add", "-A")
    _git(root, "commit", "-q", "-m", f"change {path}")


class ChangedFilesDocumentTests(unittest.TestCase):
    def _doc(self, **fields: object) -> Document:
        return Document(file="sample.el", summary="What it is.", data_flow=["flow one"], notes=["a note"],
                        **fields)

    def test_the_list_sits_between_data_flow_and_notes(self) -> None:
        text = render(self._doc(changed_files=["lib/a.el"], changed_base="main"))
        self.assertLess(text.index("* Data flow"), text.index("* Changed files"))
        self.assertLess(text.index("* Changed files"), text.index("* Notes"))

    def test_the_list_and_the_branch_it_was_compared_with_survive_a_round_trip(self) -> None:
        paths = ["lib/a.el", "b c.el", "two  spaces.el", "x/a.el", "y/a.el"]
        doc = self._doc(changed_files=paths, changed_base="main")
        again = parse(render(doc))
        self.assertEqual(again.changed_files, paths)
        self.assertEqual(again.changed_base, "main")
        self.assertIn("* Changed files · compared with main", render(doc))

    def test_each_file_shows_its_name_and_its_full_path_is_nested_under_it(self) -> None:
        text = render(self._doc(changed_files=["lib/a.el", "b c.el"], changed_base="main"))
        self.assertIn("\n  - a.el\n    - lib/a.el\n  - b c.el\n    - b c.el\n", text)

    def test_an_explanation_with_only_paths_still_reads_them_as_paths(self) -> None:
        text = render(self._doc(changed_files=["lib/a.el", "b.el"], changed_base="main"))
        earlier = (text.replace("  - a.el\n    - lib/a.el\n", "  - lib/a.el\n")
                   .replace("  - b.el\n    - b.el\n", "  - b.el\n"))
        self.assertIn("\n  - lib/a.el\n  - b.el\n", earlier)
        self.assertEqual(parse(earlier).changed_files, ["lib/a.el", "b.el"])

    def test_no_list_means_no_group_and_none_when_read(self) -> None:
        text = render(self._doc())
        self.assertNotIn("Changed files", text)
        self.assertIsNone(parse(text).changed_files)

    def test_an_empty_list_still_shows_its_heading(self) -> None:
        text = render(self._doc(changed_files=[], changed_base="main"))
        self.assertIn("* Changed files · compared with main", text)
        self.assertEqual(parse(text).changed_files, [])

    def test_without_a_base_the_heading_has_no_comparison(self) -> None:
        text = render(self._doc(changed_files=["a.el"]))
        self.assertIn("\n* Changed files\n", text)
        self.assertEqual(parse(text).changed_base, "")


class ChangedAnswersDocumentTests(unittest.TestCase):
    def _doc(self, answers: list[ChangedAnswer], files: list[str] | None = None) -> Document:
        return Document(file="sample.el", summary="What it is.", notes=["a note"],
                        changed_files=["lib/a.el"] if files is None else files, changed_base="main",
                        changed_answers=answers)

    def test_answers_sit_under_the_list_in_a_diagrams_heading(self) -> None:
        answer = ChangedAnswer(title="Flow", question="How do they relate?", answer="It flows.",
                               file="flow.mmd", created_at="2026-12-08T10:00:00")
        text = render(self._doc([answer]))
        self.assertLess(text.index("* Changed files"), text.index("** Diagrams\n*** Flow\n"))
        self.assertLess(text.index("** Diagrams"), text.index("* Notes"))
        self.assertIn("  :DIAGRAM: flow.mmd\n", text)

    def test_answers_survive_a_round_trip_in_order(self) -> None:
        answers = [
            ChangedAnswer(title="Flow", question="How?", answer="It flows.\n\nDiagram: [[file:flow.mmd][Flow]]",
                          file="flow.mmd", created_at="2026-12-08T10:00:00"),
            ChangedAnswer(title="Who calls whom", question="How?", answer="Diagram: [[file:calls.mmd][Who]]",
                          file="calls.mmd", created_at="2026-12-08T10:00:00"),
            ChangedAnswer(title="Is it risky?", question="Is it risky?", answer="No.",
                          created_at="2026-12-08T10:05:00"),
        ]
        again = parse(render(self._doc(answers)))
        self.assertEqual(again.changed_answers, answers)
        self.assertEqual(again.changed_files, ["lib/a.el"])

    def test_an_answer_without_a_diagram_has_no_file(self) -> None:
        text = render(self._doc([ChangedAnswer(title="Is it risky?", question="Is it risky?", answer="No.")]))
        self.assertIn("*** Is it risky?\n", text)
        self.assertNotIn(":DIAGRAM:", text)

    def test_a_list_without_answers_has_no_diagrams_heading(self) -> None:
        text = render(self._doc([]))
        self.assertNotIn("Diagrams", text)
        self.assertEqual(parse(text).changed_answers, [])

    def test_text_under_the_answers_is_not_read_as_files(self) -> None:
        answer = ChangedAnswer(title="Flow", question="How?", answer="- not a file\n- another point",
                               file="flow.mmd")
        again = parse(render(self._doc([answer])))
        self.assertEqual(again.changed_files, ["lib/a.el"])
        self.assertEqual(again.changed_answers[0].answer, "- not a file\n- another point")

    def test_the_question_prompt_names_the_files_and_the_question_only(self) -> None:
        prompt = build_user_prompt("changed_question", {
            "project_root": "/work/app", "base": "staging", "changed_files": "- lib/a.el\n- lib/b.el",
            "question": "How do they relate?", "changed_flow": "Flow of the change.", "retry_note": "",
            "siblings": "",
        })
        self.assertIn("compared with staging", prompt)
        self.assertIn("- lib/b.el", prompt)
        self.assertIn("How do they relate?", prompt)
        self.assertNotIn("{{", prompt)

    def test_the_question_prompt_carries_the_flow_rules_and_a_retry_note(self) -> None:
        prompt = build_user_prompt("changed_question", {
            "project_root": "/work/app", "base": "staging", "changed_files": "- lib/a.el",
            "question": "How do they relate?", "changed_flow": flow_rules(),
            "retry_note": "Your last answer broke a rule of the flow diagram: it has no messages.",
            "siblings": "Other projects sit beside this one, in /work. SIBLING BLOCK\n",
        })
        self.assertIn("The diagram that shows the change is always its flow", prompt)
        self.assertIn("In a sequenceDiagram, write the messages in the order they run", prompt)
        self.assertIn("Your last answer broke a rule of the flow diagram: it has no messages.", prompt)
        self.assertIn("SIBLING BLOCK", prompt)
        self.assertNotIn("{{", prompt)


class ChangedQuestionLinksTests(unittest.TestCase):
    ITEM = {"name": "flow", "title": "Flow", "mermaid": 'flowchart LR\n    A["[1] sample.el"]\n',
            "links": [{"element": "A", "file": "lisp/sample.el", "line": 1, "symbol": "", "number": 1}]}

    def test_a_file_link_needs_no_symbol_only_for_a_changed_files_question(self) -> None:
        structured = {"diagrams": [self.ITEM]}
        self.assertEqual(normalize_diagrams(structured, file_links=True)[0].links[0].symbol, "")
        self.assertEqual(normalize_diagrams(structured)[0].links, (), "a code link still needs its symbol")


class ChangedFilesGitTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.root = Path(self._tmp.name).resolve() / "repo"
        self.root.mkdir()

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def _repo_on_main(self) -> None:
        _git(self.root, "init", "-q", "-b", "main")
        _commit(self.root, "a.txt")
        _commit(self.root, "d.txt")

    def test_lists_what_the_branch_changed_since_it_left_main(self) -> None:
        self._repo_on_main()
        _git(self.root, "checkout", "-q", "-b", "feature")
        _commit(self.root, "a.txt", "changed\n")
        _commit(self.root, "sub/c.txt")
        _git(self.root, "rm", "-q", "d.txt")
        _git(self.root, "commit", "-q", "-m", "delete d")
        _git(self.root, "checkout", "-q", "main")
        _commit(self.root, "main_only.txt")
        _git(self.root, "checkout", "-q", "feature")
        # main moved on after the branch left it, so main_only.txt is not the branch's change, and
        # the deleted d.txt cannot be opened, so it is left out too.
        self.assertEqual(changed_files(self.root), ChangedFiles(base="main", files=["a.txt", "sub/c.txt"]))

    def test_uncommitted_edits_are_not_listed(self) -> None:
        self._repo_on_main()
        _git(self.root, "checkout", "-q", "-b", "feature")
        _commit(self.root, "a.txt", "committed\n")
        (self.root / "unsaved.txt").write_text("not committed\n", encoding="utf-8")
        self.assertEqual(changed_files(self.root).files, ["a.txt"])

    def test_a_folder_inside_the_repository_lists_only_its_own_files(self) -> None:
        self._repo_on_main()
        _git(self.root, "checkout", "-q", "-b", "feature")
        _commit(self.root, "a.txt", "changed\n")
        _commit(self.root, "sub/c.txt")
        self.assertEqual(changed_files(self.root / "sub"), ChangedFiles(base="main", files=["c.txt"]))

    def test_the_remote_default_branch_is_used_when_origin_head_names_it(self) -> None:
        self._repo_on_main()
        _git(self.root, "checkout", "-q", "-b", "feature")
        _git(self.root, "update-ref", "refs/remotes/origin/develop", "main")
        _git(self.root, "symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/develop")
        _commit(self.root, "a.txt", "changed\n")
        self.assertEqual(default_branch(self.root), "develop")
        self.assertEqual(changed_files(self.root), ChangedFiles(base="develop", files=["a.txt"]))

    def test_a_branch_with_no_changes_lists_nothing(self) -> None:
        self._repo_on_main()
        self.assertEqual(changed_files(self.root), ChangedFiles(base="main", files=[]))

    def test_without_a_main_branch_nothing_is_listed(self) -> None:
        _git(self.root, "init", "-q", "-b", "trunk")
        _commit(self.root, "a.txt")
        self.assertIsNone(default_branch(self.root))
        self.assertIsNone(changed_files(self.root))

    def test_a_folder_that_is_not_a_repository_lists_nothing(self) -> None:
        self.assertIsNone(changed_files(self.root))


class ChangedFilesRequestTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.project = Path(self._tmp.name).resolve() / "project"
        self.project.mkdir()
        self.source = make_project(self.project)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def test_the_task_needs_the_explanation_and_no_source(self) -> None:
        message = explain_message(self.project, self.source, task=CHANGED_FILES_TASK, content="",
                                  explanation_key=KEY)
        request = parse_explain(message)
        self.assertEqual(request.task, CHANGED_FILES_TASK)
        self.assertEqual(request.content, "")
        self.assertEqual(request.explanation_key, KEY)

    def test_the_question_task_needs_the_question_and_the_explanation(self) -> None:
        message = explain_message(self.project, self.source, task=CHANGED_QUESTION_TASK, content="",
                                  explanation_key=KEY, question="How do they relate?")
        request = parse_explain(message)
        self.assertEqual(request.task, CHANGED_QUESTION_TASK)
        self.assertEqual(request.question, "How do they relate?")
        self.assertEqual(request.explanation_key, KEY)
        for missing in ("question", "explanation_key"):
            with self.subTest(missing=missing):
                kwargs = {"explanation_key": KEY, "question": "How?"}
                kwargs.pop(missing)
                with self.assertRaises(BadRequest):
                    parse_explain(explain_message(self.project, self.source, task=CHANGED_QUESTION_TASK,
                                                  content="", **kwargs))

    def test_deleting_an_answer_needs_its_time_and_takes_an_optional_diagram(self) -> None:
        request = parse_explain(explain_message(self.project, self.source, task=DELETE_CHANGED_ANSWER_TASK,
                                                content="", explanation_key=KEY,
                                                question_at="2026-12-08T10:00:00+00:00",
                                                diagram="checkout-url.mmd"))
        self.assertEqual((request.question_at, request.diagram), ("2026-12-08T10:00:00+00:00", "checkout-url.mmd"))
        text_answer = parse_explain(explain_message(self.project, self.source, task=DELETE_CHANGED_ANSWER_TASK,
                                                    content="", explanation_key=KEY,
                                                    question_at="2026-12-08T10:00:00+00:00"))
        self.assertIsNone(text_answer.diagram)
        with self.assertRaises(BadRequest):
            parse_explain(explain_message(self.project, self.source, task=DELETE_CHANGED_ANSWER_TASK,
                                          content="", explanation_key=KEY, question_at="x",
                                          diagram="../escape.mmd"))
        with self.assertRaises(BadRequest):
            parse_explain(explain_message(self.project, self.source, task=DELETE_CHANGED_ANSWER_TASK,
                                          content="", explanation_key=KEY))

    def test_the_task_without_an_explanation_key_is_refused(self) -> None:
        message = explain_message(self.project, self.source, task=CHANGED_FILES_TASK, content="")
        with self.assertRaises(BadRequest):
            parse_explain(message)


if __name__ == "__main__":
    unittest.main()
