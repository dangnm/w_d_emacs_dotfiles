"""Versions of explanations: the names of content, carrying an explanation over, and the version bookkeeping."""

from __future__ import annotations

import json
import subprocess
import tempfile
import unittest
from pathlib import Path

from engine.cache import ExplanationCache
from engine.carry import GAP_CHUNK_LINES, annotate, copy_diagrams, line_map, pieces, remap, uncovered, worth_carrying
from engine.models.response import detail_fingerprint
from engine.org import DetailLine, Document, Question, Section
from engine.versions import SOURCE_NAME, VERSIONS_NAME, WORKING_KEEP, Versions, blob_id


def _section(identifier: str, start: int, end: int, **extra: object) -> Section:
    return Section(id=identifier, source_start=start, source_end=end, title="",
                   explanation=f"about {identifier}", **extra)  # type: ignore[arg-type]


class BlobIdTests(unittest.TestCase):
    def test_matches_the_id_git_gives_the_same_bytes(self) -> None:
        for text in ["", "a\n", "(defun x ()\n  \"é\")\n", "no newline at the end", "tab\tand\r\nCRLF\n"]:
            git = subprocess.run(["git", "hash-object", "--stdin"], input=text.encode("utf-8"),
                                 capture_output=True, check=True).stdout.decode("ascii").strip()
            self.assertEqual(blob_id(text), git, repr(text))


class CarryTests(unittest.TestCase):
    OLD = ["one", "two", "three", "four"]

    def test_lines_that_are_the_same_are_mapped_and_an_insertion_shifts_the_rest(self) -> None:
        self.assertEqual(line_map(["a", "b", "c"], ["x", "a", "b", "c"]), {1: 2, 2: 3, 3: 4})
        self.assertEqual(line_map(self.OLD, self.OLD), {1: 1, 2: 2, 3: 3, 4: 4})

    def test_a_section_survives_when_all_its_lines_are_unchanged_and_moves_with_them(self) -> None:
        new = ["zero", "one", "two", "THREE", "four"]
        doc = Document(sections=[
            _section("s1", 1, 2, detail_fingerprint=detail_fingerprint(self.OLD, 1, 2),
                     followups=[Question(question="why?", answer="because", created_at="t")],
                     detail=[DetailLine(line=1, explanation="first")],
                     line_followups=[Question(question="line?", answer="yes", created_at="t", line=2,
                                              fingerprint=detail_fingerprint(self.OLD, 2, 2))]),
            _section("s2", 3, 4),
        ])
        moved = remap(doc, self.OLD, new)
        self.assertEqual([section.id for section in moved.sections], ["s1"])
        kept = moved.sections[0]
        self.assertEqual((kept.source_start, kept.source_end), (2, 3))
        self.assertEqual([entry.question for entry in kept.followups], ["why?"])
        self.assertEqual([item.line for item in kept.detail], [2])
        self.assertEqual(kept.detail_fingerprint, detail_fingerprint(new, 2, 3))
        self.assertEqual([(entry.question, entry.line) for entry in kept.line_followups], [("line?", 3)])
        self.assertEqual(kept.line_followups[0].fingerprint, detail_fingerprint(new, 3, 3))

    def test_uncovered_lines_are_cut_into_pieces_of_a_few_dozen_lines(self) -> None:
        sections = [_section("a", 1, 2), _section("b", 5, 5)]
        self.assertEqual(uncovered(sections, 8), [(3, 4), (6, 8)])
        self.assertEqual(pieces([(1, GAP_CHUNK_LINES * 2 + 5)]),
                         [(1, GAP_CHUNK_LINES), (GAP_CHUNK_LINES + 1, GAP_CHUNK_LINES * 2),
                          (GAP_CHUNK_LINES * 2 + 1, GAP_CHUNK_LINES * 2 + 5)])

    def test_a_carry_is_made_only_when_enough_of_the_file_survives_in_few_pieces(self) -> None:
        kept = [_section("a", 1, 6)]
        self.assertTrue(worth_carrying(kept, 10, [(7, 10)]))
        self.assertFalse(worth_carrying([_section("a", 1, 2)], 10, [(3, 10)]))
        self.assertFalse(worth_carrying(kept, 10, [(7, 7)] * 7))
        self.assertFalse(worth_carrying([], 10, [(1, 10)]))

    def test_a_full_explanation_keeps_the_questions_on_lines_that_did_not_change(self) -> None:
        old = ["a", "b", "c"]
        new = ["a", "B", "c"]
        unchanged = Question(question="about a?", answer="x", created_at="t", line=1,
                             fingerprint=detail_fingerprint(old, 1, 1))
        changed = Question(question="about b?", answer="y", created_at="t", line=2,
                           fingerprint=detail_fingerprint(old, 2, 2))
        doc = Document(sections=[_section("s", 1, 3, line_followups=[unchanged, changed])])
        annotated = annotate(doc, old, new).sections[0]
        self.assertEqual((annotated.source_start, annotated.source_end), (1, 3))
        self.assertEqual([(entry.question, entry.line) for entry in annotated.line_followups], [("about a?", 1)])
        # The fingerprint stays the old one, so the carry compares it with the new text.
        self.assertEqual(annotated.line_followups[0].fingerprint, unchanged.fingerprint)

    def test_a_diagram_copied_where_its_name_is_taken_gets_a_new_name_and_its_link_follows(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            cache = ExplanationCache(Path(tmp))
            source = Path(tmp) / "source"
            target = Path(tmp) / "target"
            cache.put(source / "flow.mmd", "sequenceDiagram\nA->>B: from source\n")
            cache.put(target / "flow.mmd", "sequenceDiagram\nC->>D: already there\n")
            doc = Document(sections=[Section(
                id="s", source_start=1, source_end=2, title="", explanation="See [[file:flow.mmd][the flow]].",
                followups=[Question(question="q", answer="[[file:flow.mmd][x]]", created_at="t")])])
            copy_diagrams(cache, source, target, doc)
            self.assertEqual(doc.sections[0].explanation, "See [[file:flow-2.mmd][the flow]].")
            self.assertEqual(doc.sections[0].followups[0].answer, "[[file:flow-2.mmd][x]]")
            self.assertEqual((target / "flow-2.mmd").read_text(encoding="utf-8"),
                             "sequenceDiagram\nA->>B: from source\n")
            self.assertIn("already there", (target / "flow.mmd").read_text(encoding="utf-8"))


class VersionsTests(unittest.TestCase):
    """The bookkeeping in a folder that is not a repository: every content is a working copy."""

    RELPATH = "lisp/sample.el"

    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.root = str(Path(self._tmp.name).resolve() / "project")
        Path(self.root).mkdir()
        self.cache = ExplanationCache(Path(self._tmp.name) / "cache")
        self.versions = Versions(self.cache)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def _explain(self, text: str) -> Path:
        """Store an explanation of TEXT, as the engine does, and note its version."""
        blob = blob_id(text)
        folder = self.cache.explanation_folder(self.root, self.RELPATH, blob)
        self.cache.put(folder / "whole-file-English-00000000.org", f"#+BLOB: {blob}\n")
        self.cache.put(folder / SOURCE_NAME, text)
        self.versions.record(self.root, self.RELPATH, blob)
        return folder

    def test_working_copies_are_kept_to_the_last_ten_and_the_older_ones_are_removed(self) -> None:
        folders = [self._explain(f"version {number}\n") for number in range(WORKING_KEEP + 2)]
        listed = self.versions.recent_working(self.root, self.RELPATH)
        self.assertEqual(listed, [blob_id(f"version {number}\n") for number in range(2, WORKING_KEEP + 2)])
        self.assertFalse(folders[0].exists())
        self.assertFalse(folders[1].exists())
        self.assertTrue(folders[2].exists())
        data = json.loads((self.cache.file_folder(self.root, self.RELPATH) / VERSIONS_NAME).read_text("utf-8"))
        self.assertEqual(data["working"], listed)

    def test_base_candidates_are_the_recent_working_copies_newest_first(self) -> None:
        for text in ["first\n", "second\n"]:
            self._explain(text)
        current = blob_id("current\n")
        self.assertEqual(list(self.versions.base_candidates(self.root, self.RELPATH, current)),
                         [blob_id("second\n"), blob_id("first\n")])
        self.assertEqual(list(self.versions.base_candidates(self.root, self.RELPATH, blob_id("second\n"))),
                         [blob_id("first\n")])

    def test_source_text_is_kept_beside_each_explanation(self) -> None:
        folder = self._explain("kept\n")
        self.assertEqual((folder / SOURCE_NAME).read_text(encoding="utf-8"), "kept\n")


if __name__ == "__main__":
    unittest.main()
