"""The read-only tools of the API backend stay inside the allowed folders, and their output is bounded."""

from __future__ import annotations

import os
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from engine.api import sandbox as sandbox_module
from engine.api.sandbox import READ_MAX_LINES, Sandbox


class SandboxTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        base = Path(self._tmp.name).resolve()
        self.root = base / "project"
        (self.root / "lib").mkdir(parents=True)
        self.sibling = base / "sibling"
        self.sibling.mkdir()
        (self.sibling / "shared.py").write_text("SHARED = 1\n", encoding="utf-8")
        (self.root / "lib" / "a.py").write_text("def f():\n    return SHARED\n# TODO later\n", encoding="utf-8")
        self.secret = base / "outside-secret.txt"
        self.secret.write_text("TOP SECRET\n", encoding="utf-8")
        os.symlink(self.secret, self.root / "link-out.txt")
        self.sandbox = Sandbox(self.root, [self.sibling])

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def test_read_numbers_the_lines_and_takes_a_relative_path(self) -> None:
        text, error = self.sandbox.run("Read", {"file_path": "lib/a.py"})
        self.assertFalse(error)
        self.assertEqual(text.splitlines()[0], "1\tdef f():")
        self.assertIn("3\t# TODO later", text)

    def test_read_takes_an_offset_and_a_limit_and_says_what_is_left(self) -> None:
        text, _ = self.sandbox.run("Read", {"file_path": "lib/a.py", "offset": 2, "limit": 1})
        self.assertEqual(text.splitlines()[0], "2\t    return SHARED")
        self.assertIn("more lines; read on with offset 3", text)

    def test_a_folder_next_to_the_project_can_be_read_by_its_absolute_path(self) -> None:
        text, error = self.sandbox.run("Read", {"file_path": str(self.sibling / "shared.py")})
        self.assertFalse(error)
        self.assertIn("SHARED = 1", text)

    def test_a_symlink_inside_the_project_cannot_reach_a_file_outside_the_allowed_folders(self) -> None:
        text, error = self.sandbox.run("Read", {"file_path": "link-out.txt"})
        self.assertTrue(error)
        self.assertNotIn("TOP SECRET", text)

    def test_a_dot_dot_path_cannot_leave_the_allowed_folders(self) -> None:
        text, error = self.sandbox.run("Read", {"file_path": "../outside-secret.txt"})
        self.assertTrue(error)
        self.assertNotIn("TOP SECRET", text)

    def test_an_absolute_path_outside_the_allowed_folders_is_refused(self) -> None:
        _, error = self.sandbox.run("Read", {"file_path": str(self.secret)})
        self.assertTrue(error)

    def test_a_binary_file_is_not_returned(self) -> None:
        (self.root / "image.bin").write_bytes(b"\x00\x01binary")
        text, error = self.sandbox.run("Read", {"file_path": "image.bin"})
        self.assertTrue(error)
        self.assertIn("binary", text)

    def test_read_caps_the_number_of_lines_it_returns(self) -> None:
        big = self.root / "big.txt"
        big.write_text("\n".join(f"line {n}" for n in range(READ_MAX_LINES + 50)), encoding="utf-8")
        text, _ = self.sandbox.run("Read", {"file_path": "big.txt", "limit": 10 ** 9})
        self.assertEqual(len(text.splitlines()), READ_MAX_LINES + 1)  # the lines, then the note

    def test_grep_finds_matches_in_the_project_and_reports_file_and_line(self) -> None:
        text, error = self.sandbox.run("Grep", {"pattern": "TODO|SHARED"})
        self.assertFalse(error)
        self.assertIn("lib/a.py:3: # TODO later", text)
        self.assertIn("lib/a.py:2:     return SHARED", text)

    def test_grep_can_search_the_folder_next_to_the_project(self) -> None:
        text, error = self.sandbox.run("Grep", {"pattern": "SHARED =", "path": str(self.sibling)})
        self.assertFalse(error)
        self.assertIn("SHARED = 1", text)

    def test_grep_filters_by_file_name_and_reports_no_matches(self) -> None:
        self.assertEqual(self.sandbox.run("Grep", {"pattern": "TODO", "glob": "*.md"})[0], "no matches")

    def test_grep_skips_symlinks_that_point_outside(self) -> None:
        text, _ = self.sandbox.run("Grep", {"pattern": "TOP SECRET"})
        self.assertEqual(text, "no matches")

    def test_grep_reports_a_bad_pattern_as_an_error(self) -> None:
        _, error = self.sandbox.run("Grep", {"pattern": "("})
        self.assertTrue(error)

    def test_glob_lists_files_under_the_project_and_skips_symlinks_outside(self) -> None:
        text, error = self.sandbox.run("Glob", {"pattern": "**/*"})
        self.assertFalse(error)
        self.assertIn("lib/a.py", text)
        self.assertNotIn("link-out.txt", text)
        self.assertNotIn("outside-secret", text)

    def test_glob_refuses_an_absolute_pattern(self) -> None:
        _, error = self.sandbox.run("Glob", {"pattern": "/etc/*"})
        self.assertTrue(error)

    def test_an_unknown_tool_is_an_error_not_a_crash(self) -> None:
        text, error = self.sandbox.run("Bash", {"command": "ls"})
        self.assertTrue(error)
        self.assertIn("no tool named Bash", text)

    def test_missing_arguments_are_reported(self) -> None:
        _, error = self.sandbox.run("Read", {})
        self.assertTrue(error)

    def test_only_the_three_read_only_tools_are_declared(self) -> None:
        self.assertEqual([spec.name for spec in sandbox_module.TOOL_SPECS], ["Read", "Grep", "Glob"])


class SearchTests(unittest.TestCase):
    """The search finds the same lines with ripgrep, when it is installed, and with the search in Python."""

    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.root = Path(self._tmp.name).resolve() / "project"
        (self.root / "src").mkdir(parents=True)
        (self.root / "src" / "a.py").write_text("def f():\n    return 1  # TODO\n", encoding="utf-8")
        (self.root / "src" / "b.txt").write_text("nothing here\nTODO again\n", encoding="utf-8")
        (self.root / "node_modules").mkdir()
        (self.root / "node_modules" / "skip.js").write_text("TODO skipped\n", encoding="utf-8")
        self.sandbox = Sandbox(self.root)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def _lines(self, args: dict[str, str]) -> list[str]:
        text, error = self.sandbox.run("Grep", args)
        self.assertFalse(error, text)
        return sorted(text.splitlines())

    def test_ripgrep_and_the_python_search_find_the_same_lines(self) -> None:
        with_search = self._lines({"pattern": "TODO"})
        with mock.patch.object(sandbox_module.shutil, "which", return_value=None):
            in_python = self._lines({"pattern": "TODO"})
        self.assertEqual(with_search, in_python)
        self.assertIn("src/a.py:2:     return 1  # TODO", in_python)
        self.assertIn("src/b.txt:2: TODO again", in_python)
        self.assertFalse(any("node_modules" in line for line in in_python))

    def test_a_file_name_pattern_limits_the_files_for_both_searches(self) -> None:
        with_search = self._lines({"pattern": "TODO", "glob": "*.txt"})
        with mock.patch.object(sandbox_module.shutil, "which", return_value=None):
            in_python = self._lines({"pattern": "TODO", "glob": "*.txt"})
        self.assertEqual(with_search, ["src/b.txt:2: TODO again"])
        self.assertEqual(in_python, ["src/b.txt:2: TODO again"])


if __name__ == "__main__":
    unittest.main()
