"""Sibling projects beside a project, and the answers they saved about their own changes."""

from __future__ import annotations

import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from engine import changed_store, siblings
from engine.cache import ExplanationCache
from engine.org import ChangedAnswer, Document, Question
from engine.versions import head_commit


def _git(root: Path, *args: str) -> None:
    subprocess.run(["git", "-C", str(root), "-c", "user.name=Test", "-c", "user.email=test@example.com",
                    "-c", "commit.gpgsign=false", *args], check=True, capture_output=True)


def _repo_with_commit(root: Path) -> str:
    """Make ROOT a git repository on main with one commit, and return that commit."""
    root.mkdir(parents=True)
    _git(root, "init", "-q", "-b", "main")
    (root / "README.md").write_text("x\n", encoding="utf-8")
    _git(root, "add", "-A")
    _git(root, "commit", "-q", "-m", "base")
    head = head_commit(str(root))
    assert head is not None
    return head


def _answer(question: str, answer: str, followups: list[Question] | None = None) -> ChangedAnswer:
    return ChangedAnswer(title=question, question=question, answer=answer, file="",
                         created_at="2026-12-01T10:00:00.000001+00:00", followups=followups or [])


class SiblingProjectsTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.base = Path(self._tmp.name).resolve()
        self.project = self.base / "keypay"
        _repo_with_commit(self.project)
        _repo_with_commit(self.base / "shop-web")
        (self.base / "notes").mkdir()
        (self.base / "readme.txt").write_text("x\n", encoding="utf-8")

    def test_lists_the_git_repositories_beside_the_project_and_not_the_project_itself(self) -> None:
        self.assertEqual(siblings.sibling_projects(self.project), [self.base / "shop-web"])

    def test_a_folder_that_is_not_a_repository_is_not_a_sibling(self) -> None:
        self.assertNotIn(self.base / "notes", siblings.sibling_projects(self.project))

    def test_nothing_is_a_sibling_when_the_project_sits_in_the_home_folder(self) -> None:
        with mock.patch("pathlib.Path.home", return_value=self.base):
            self.assertEqual(siblings.sibling_projects(self.project), [])
            self.assertIsNone(siblings.sibling_folder(self.project))

    def test_the_root_is_not_a_sibling_folder(self) -> None:
        self.assertIsNone(siblings.sibling_folder(Path("/keypay")))


class SavedAnswersBlockTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.base = Path(self._tmp.name).resolve()
        self.project = self.base / "keypay"
        _repo_with_commit(self.project)
        self.frontend = self.base / "shop-web"
        self.head = _repo_with_commit(self.frontend)
        self.cache = ExplanationCache(self.base / "state" / "cache")

    def _save(self, root: Path, head: str, *, answers: list[ChangedAnswer] | None = None,
              files: list[str] | None = ("src/checkout.ts",)) -> None:
        store = Document(file="Changed files", project=str(root), changed_files=None if files is None else list(files),
                         changed_base="main", changed_answers=list(answers or []))
        changed_store.save(self.cache, str(root), head, store)

    def test_a_project_with_no_saved_answers_is_still_told_about_its_siblings(self) -> None:
        block = siblings.prompt_block(self.cache, self.project)
        self.assertIn(f"Other projects sit beside this one, in {self.base}.", block)
        self.assertIn("None of these projects has saved answers at its current commit.", block)
        self.assertNotIn("shop-web, at commit", block)

    def test_a_project_with_no_siblings_gets_no_block(self) -> None:
        with mock.patch("pathlib.Path.home", return_value=self.base):
            self.assertEqual(siblings.prompt_block(self.cache, self.project), "")

    def test_the_saved_list_and_answers_at_the_current_commit_are_given(self) -> None:
        follow = Question(question="Does it block payroll?", answer="No.", created_at="2026-12-01T11:00:00")
        self._save(self.frontend, self.head,
                   answers=[_answer("Why does checkout need the pay date?",
                                    "It shows a warning before finalise.\nIt does not block it.", [follow])])
        block = siblings.prompt_block(self.cache, self.project)
        self.assertIn(f"shop-web, at commit {self.head[:12]} ({self.frontend}):", block)
        self.assertIn("compared with main", block)
        self.assertIn("  - src/checkout.ts", block)
        self.assertIn("  Question: Why does checkout need the pay date?", block)
        self.assertIn("    Answer: It shows a warning before finalise.", block)
        self.assertIn("      It does not block it.", block)
        self.assertIn("    Follow-up question: Does it block payroll?", block)
        self.assertIn("      Answer: No.", block)
        self.assertNotIn("None of these projects", block)

    def test_a_store_for_another_commit_is_not_used(self) -> None:
        self._save(self.frontend, self.head, answers=[_answer("Old question?", "Old answer.")])
        _git(self.frontend, "commit", "-q", "--allow-empty", "-m", "a newer commit")
        block = siblings.prompt_block(self.cache, self.project)
        self.assertNotIn("Old answer.", block)
        self.assertIn("None of these projects has saved answers at its current commit.", block)

    def test_a_store_with_no_list_says_so(self) -> None:
        # A store keeps its answers only with its list, so a store without one has nothing to give.
        self._save(self.frontend, self.head, files=None)
        block = siblings.prompt_block(self.cache, self.project)
        self.assertIn("No changed files list is saved for this commit.", block)
        self.assertIn("No answers are saved about its changes.", block)

    def test_reading_writes_nothing(self) -> None:
        self._save(self.frontend, self.head, answers=[_answer("Why?", "Because.")])
        before = sorted(path.relative_to(self.base) for path in self.base.rglob("*"))
        siblings.prompt_block(self.cache, self.project)
        self.assertEqual(sorted(path.relative_to(self.base) for path in self.base.rglob("*")), before)

    def test_a_sibling_that_was_never_explained_is_not_asked_about_git(self) -> None:
        with mock.patch("engine.siblings.head_commit", wraps=head_commit) as asked:
            siblings.prompt_block(self.cache, self.project)
        asked.assert_not_called()

    def test_a_long_answer_is_cut_to_the_project_limit(self) -> None:
        self._save(self.frontend, self.head, answers=[_answer("Long?", "word " * 4000)])
        block = siblings.prompt_block(self.cache, self.project)
        self.assertIn("the rest of its saved answers is not shown", block)
        self.assertLess(len(block), siblings.MAX_CHARS_PER_PROJECT + 1000)

    def test_projects_past_the_total_limit_are_named_and_left_out(self) -> None:
        backend = self.base / "backend-api"
        backend_head = _repo_with_commit(backend)
        self._save(backend, backend_head, answers=[_answer("Why?", "Backend answer.")])
        self._save(self.frontend, self.head, answers=[_answer("Why?", "Frontend answer.")])
        with mock.patch("engine.siblings.MAX_CHARS_TOTAL", 1):
            block = siblings.prompt_block(self.cache, self.project)
        self.assertIn("Saved answers for backend-api, shop-web are not shown", block)
        self.assertNotIn("Frontend answer.", block)
        self.assertNotIn("Backend answer.", block)


if __name__ == "__main__":
    unittest.main()
