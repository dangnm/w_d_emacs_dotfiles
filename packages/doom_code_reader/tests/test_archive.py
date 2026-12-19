"""Export and import of saved explanations (engine/archive.py), and the two engine messages that run them."""

from __future__ import annotations

import json
import tempfile
import unittest
import zipfile
from datetime import datetime, timezone
from pathlib import Path

from engine import archive
from engine.cache import ExplanationCache, explanation_name, make_key, project_folder
from engine.changed_store import STORE_NAME
from engine.org import ChangedAnswer, Document, parse, render
from engine.requests import RequestRegistry
from engine.claude.session import SessionStore
from engine.orchestrator import Orchestrator

from tests.helpers import Collector, EnvPatch, explain_message, fake_env, make_config, make_project

WHEN = datetime(2026, 12, 19, 10, 0, tzinfo=timezone.utc)
BLOB = "a" * 40
OTHER_BLOB = "c" * 40
COMMIT = "b" * 40
FILE = "lib/x.py"


def explanation(cache: ExplanationCache, root: str, rel: str, blob: str, *, link: str | None = None,
                with_parts: bool = True, key_parts: dict | None = None,
                mention: str | None = None) -> tuple[Path, str, dict]:
    """Save a whole-file explanation the way the engine does, with its key inputs when WITH_PARTS."""
    parts = {
        "context_version": 1,
        "task": "explain_file",
        "blob": blob,
        "target": ["whole_file"],
        "symbol": None,
        "explain_language": "English",
        "model": None,
        "project_root": root,
        "file": rel,
        "prompt": "f" * 64,
    }
    key = make_key(parts)
    summary = "It does one thing."
    if link:
        summary += f" See [[file:{link}][Flow]]."
    if mention:
        summary += f" The code is at {mention}."
    stored = key_parts if key_parts is not None else (parts if with_parts else None)
    doc = Document(file=rel, project=root, key=key, key_parts=stored, model="default", blob=blob, summary=summary)
    path = cache.location(root, rel, "whole-file", "English", key, blob)
    cache.put(path, render(doc))
    return path, key, parts


class ExportImportTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        base = Path(self._tmp.name).resolve()
        self.src_root = str(base / "laptop" / "proj")
        self.dst_root = str(base / "desk" / "proj")
        Path(self.src_root).mkdir(parents=True)
        Path(self.dst_root).mkdir(parents=True)
        self.src = ExplanationCache(base / "cache-src")
        self.dst = ExplanationCache(base / "cache-dst")
        self.zip = base / "out" / "export.zip"
        self.zip.parent.mkdir()

    def _folder(self, cache: ExplanationCache, root: str, rel: str = FILE, blob: str = BLOB) -> Path:
        return cache.explanation_folder(root, rel, blob)

    def _export(self) -> archive.ExportResult:
        return archive.export_project(self.src, self.src_root, self.zip, when=WHEN)

    def test_explanation_and_diagram_move_to_the_new_root_with_a_rebuilt_key(self) -> None:
        _path, key, parts = explanation(self.src, self.src_root, FILE, BLOB, link="flow.mmd")
        folder = self._folder(self.src, self.src_root)
        self.src.put(folder / "flow.mmd", "sequenceDiagram\n  A->>B: hi\n")
        self.src.put(folder / "source.txt", "print(1)\n")

        exported = self._export()
        self.assertTrue(exported.written)
        self.assertEqual((exported.explanations, exported.diagrams), (1, 1))

        imported = archive.import_project(self.dst, self.dst_root, self.zip)
        self.assertEqual((imported.explanations, imported.keys_rebuilt, imported.keys_kept), (1, 1, 0))
        self.assertEqual(imported.diagrams, 1)
        self.assertEqual(imported.warnings, [])

        new_key = make_key({**parts, "project_root": self.dst_root})
        found = self.dst.locate(self.dst_root, FILE, new_key)
        self.assertIsNotNone(found, "the explanation is found by its rebuilt key")
        path, text = found
        self.assertEqual(path.name, explanation_name("whole-file", "English", new_key))
        self.assertIn(f"#+PROJECT: {self.dst_root}", text)
        self.assertIn(f"#+KEY: {new_key}", text)
        self.assertNotIn(self.src_root, text)
        self.assertEqual(parse(text).key, new_key)
        self.assertIsNone(self.dst.locate(self.dst_root, FILE, key), "the old key no longer names a file here")

        destination = self._folder(self.dst, self.dst_root)
        self.assertEqual((destination / "flow.mmd").read_text(encoding="utf-8"), "sequenceDiagram\n  A->>B: hi\n")
        self.assertEqual((destination / "source.txt").read_text(encoding="utf-8"), "print(1)\n")

    def test_absolute_paths_in_the_text_follow_the_project_but_not_its_look_alikes(self) -> None:
        sibling = f"{self.src_root}-archive/old.py"
        explanation(self.src, self.src_root, FILE, BLOB,
                    mention=f"{self.src_root}/{FILE} and {sibling}")
        archive.export_project(self.src, self.src_root, self.zip, when=WHEN)

        archive.import_project(self.dst, self.dst_root, self.zip)

        _path, key, parts = explanation(self.src, self.src_root, FILE, BLOB,
                                        mention=f"{self.src_root}/{FILE} and {sibling}")
        found = self.dst.locate(self.dst_root, FILE, make_key({**parts, "project_root": self.dst_root}))
        self.assertIsNotNone(found)
        text = found[1]
        self.assertIn(f"The code is at {self.dst_root}/{FILE} and {sibling}.", text)
        self.assertNotIn(f"{self.src_root}/{FILE}", text)

    def test_an_explanation_without_key_inputs_keeps_its_key(self) -> None:
        _path, key, _parts = explanation(self.src, self.src_root, FILE, BLOB, with_parts=False)
        archive.export_project(self.src, self.src_root, self.zip, when=WHEN)

        imported = archive.import_project(self.dst, self.dst_root, self.zip)

        self.assertEqual((imported.explanations, imported.keys_rebuilt, imported.keys_kept), (1, 0, 1))
        found = self.dst.locate(self.dst_root, FILE, key)
        self.assertIsNotNone(found, "the explanation keeps its name and key")
        self.assertIn(f"#+PROJECT: {self.dst_root}", found[1])

    def test_inputs_that_do_not_give_the_key_are_not_used_to_rebuild_it(self) -> None:
        tampered = {"context_version": 1, "task": "explain_block", "blob": BLOB, "target": [1, 2], "symbol": "x",
                    "explain_language": "English", "model": None, "project_root": self.src_root, "file": FILE,
                    "prompt": "f" * 64}
        _path, key, _parts = explanation(self.src, self.src_root, FILE, BLOB, key_parts=tampered)
        archive.export_project(self.src, self.src_root, self.zip, when=WHEN)

        imported = archive.import_project(self.dst, self.dst_root, self.zip)

        self.assertEqual((imported.keys_rebuilt, imported.keys_kept), (0, 1))
        self.assertIsNotNone(self.dst.locate(self.dst_root, FILE, key))

    def test_a_second_import_adds_nothing(self) -> None:
        explanation(self.src, self.src_root, FILE, BLOB)
        archive.export_project(self.src, self.src_root, self.zip, when=WHEN)
        archive.import_project(self.dst, self.dst_root, self.zip)

        again = archive.import_project(self.dst, self.dst_root, self.zip)

        self.assertEqual((again.explanations, again.present), (0, 1))

    def test_a_diagram_name_taken_by_other_text_gets_a_new_name_and_the_link_follows(self) -> None:
        explanation(self.src, self.src_root, FILE, BLOB, link="flow.mmd")
        self.src.put(self._folder(self.src, self.src_root) / "flow.mmd", "graph TD\n  A-->B\n")
        archive.export_project(self.src, self.src_root, self.zip, when=WHEN)
        self.dst.put(self._folder(self.dst, self.dst_root) / "flow.mmd", "graph LR\n  X-->Y\n")

        imported = archive.import_project(self.dst, self.dst_root, self.zip)

        folder = self._folder(self.dst, self.dst_root)
        self.assertEqual((folder / "flow.mmd").read_text(encoding="utf-8"), "graph LR\n  X-->Y\n")
        self.assertEqual((folder / "flow-2.mmd").read_text(encoding="utf-8"), "graph TD\n  A-->B\n")
        document = next(folder.glob("whole-file-*.org")).read_text(encoding="utf-8")
        self.assertIn("[[file:flow-2.mmd]", document)
        self.assertNotIn("[[file:flow.mmd]", document)
        self.assertEqual(imported.diagrams, 1, "only the renamed copy is written; the project's flow.mmd is kept")

    def test_stores_are_merged_and_their_answers_keep_their_diagrams(self) -> None:
        commit_src = self.src.commit_folder(self.src_root, COMMIT)
        self.src.put(commit_src / "diagram.mmd", "sequenceDiagram\n  A->>B: new\n")
        imported_store = Document(file="Changed files", project=self.src_root, changed_files=["lib/x.py"],
                                  changed_base="main", changed_answers=[ChangedAnswer(
                                      title="Flow", question="How?", answer="Yes.\n\nDiagram: [[file:diagram.mmd][Flow]]",
                                      file="diagram.mmd", created_at="2026-12-18T09:00:00+00:00")])
        self.src.put(commit_src / STORE_NAME, render(imported_store))
        archive.export_project(self.src, self.src_root, self.zip, when=WHEN)

        commit_dst = self.dst.commit_folder(self.dst_root, COMMIT)
        self.dst.put(commit_dst / "diagram.mmd", "graph TD\n  Mine-->Yours\n")
        held = Document(file="Changed files", project=self.dst_root, changed_files=[], changed_answers=[ChangedAnswer(
            title="Mine", question="Mine?", answer="Mine.", file="", created_at="2026-12-17T09:00:00+00:00")])
        self.dst.put(commit_dst / STORE_NAME, render(held))

        imported = archive.import_project(self.dst, self.dst_root, self.zip)

        self.assertEqual(imported.answers, 1)
        merged = parse((commit_dst / STORE_NAME).read_text(encoding="utf-8"))
        self.assertEqual([answer.question for answer in merged.changed_answers], ["Mine?", "How?"])
        self.assertEqual(merged.changed_files, [], "the project's own list is kept")
        self.assertEqual(merged.project, self.dst_root)
        adopted = merged.changed_answers[1]
        self.assertEqual(adopted.file, "diagram-2.mmd")
        self.assertIn("[[file:diagram-2.mmd]", adopted.answer)
        self.assertEqual((commit_dst / "diagram-2.mmd").read_text(encoding="utf-8"),
                         "sequenceDiagram\n  A->>B: new\n")
        self.assertEqual((commit_dst / "diagram.mmd").read_text(encoding="utf-8"), "graph TD\n  Mine-->Yours\n")

    def test_a_store_without_a_list_is_left_as_it_is(self) -> None:
        commit_src = self.src.commit_folder(self.src_root, COMMIT)
        incoming = Document(file="Changed files", project=self.src_root, changed_files=None, changed_answers=[
            ChangedAnswer(title="T", question="Q?", answer="A.", file="", created_at="2026-12-18T09:00:00+00:00")])
        self.src.put(commit_src / STORE_NAME, render(incoming))
        archive.export_project(self.src, self.src_root, self.zip, when=WHEN)
        commit_dst = self.dst.commit_folder(self.dst_root, COMMIT)
        before = render(Document(file="Changed files", project=self.dst_root, changed_files=None))
        self.dst.put(commit_dst / STORE_NAME, before)

        imported = archive.import_project(self.dst, self.dst_root, self.zip)

        self.assertEqual(imported.answers, 0)
        self.assertEqual((commit_dst / STORE_NAME).read_text(encoding="utf-8"), before)

    def test_a_store_that_the_project_lacks_is_imported_with_its_list(self) -> None:
        commit_src = self.src.commit_folder(self.src_root, COMMIT)
        store = Document(file="Changed files", project=self.src_root, changed_files=["lib/x.py"], changed_base="main")
        self.src.put(commit_src / STORE_NAME, render(store))
        archive.export_project(self.src, self.src_root, self.zip, when=WHEN)

        imported = archive.import_project(self.dst, self.dst_root, self.zip)

        text = (self.dst.commit_folder(self.dst_root, COMMIT) / STORE_NAME).read_text(encoding="utf-8")
        self.assertIn(f"#+PROJECT: {self.dst_root}", text)
        self.assertEqual(imported.answers, 0)

    def test_commit_indexes_and_version_lists_are_merged(self) -> None:
        self.src.put(self.src.commit_folder(self.src_root, COMMIT) / "index.json",
                     json.dumps({"commit": COMMIT, "files": {FILE: BLOB}}))
        self.src.put(self.src.file_folder(self.src_root, FILE) / ".versions.json",
                     json.dumps({"working": [BLOB]}))
        archive.export_project(self.src, self.src_root, self.zip, when=WHEN)
        self.dst.put(self.dst.commit_folder(self.dst_root, COMMIT) / "index.json",
                     json.dumps({"commit": COMMIT, "files": {"lib/y.py": OTHER_BLOB}}))
        self.dst.put(self.dst.file_folder(self.dst_root, FILE) / ".versions.json",
                     json.dumps({"working": [OTHER_BLOB]}))

        archive.import_project(self.dst, self.dst_root, self.zip)

        index = json.loads((self.dst.commit_folder(self.dst_root, COMMIT) / "index.json").read_text(encoding="utf-8"))
        self.assertEqual(index["files"], {"lib/x.py": BLOB, "lib/y.py": OTHER_BLOB})
        versions = json.loads((self.dst.file_folder(self.dst_root, FILE) / ".versions.json").read_text(encoding="utf-8"))
        self.assertEqual(versions["working"], [BLOB, OTHER_BLOB])

    def test_an_export_of_nothing_writes_no_file(self) -> None:
        result = self._export()
        self.assertFalse(result.written)
        self.assertFalse(self.zip.exists())

    def test_files_that_are_not_saved_explanations_are_not_exported(self) -> None:
        explanation(self.src, self.src_root, FILE, BLOB)
        self.src.put(self.src.project_folder_path(self.src_root) / "notes.txt", "not an explanation")
        self.src.put(self.src.project_folder_path(self.src_root) / ".tmp-abc.org", "half written")

        result = self._export()

        with zipfile.ZipFile(self.zip) as archive_file:
            names = archive_file.namelist()
        self.assertEqual(result.explanations, 1)
        self.assertNotIn("cache/notes.txt", names)
        self.assertFalse(any(".tmp-" in name for name in names))

    def test_archives_that_are_not_safe_or_not_ours_are_refused(self) -> None:
        cases = {
            "not a zip": None,
            "no manifest": {"cache/x.txt": "x"},
            "wrong format": {"manifest.json": json.dumps({"format": "other", "version": 1})},
            "newer version": {"manifest.json": json.dumps({"format": archive.FORMAT, "version": 99})},
            "parent path": {"manifest.json": _manifest(), "cache/../escape.org": "x"},
            "absolute path": {"manifest.json": _manifest(), "/etc/passwd": "x"},
        }
        for label, members in cases.items():
            with self.subTest(label):
                path = self.zip.parent / f"{label.replace(' ', '-')}.zip"
                if members is None:
                    path.write_text("plain text", encoding="utf-8")
                else:
                    with zipfile.ZipFile(path, "w") as handle:
                        for name, data in members.items():
                            handle.writestr(name, data)
                with self.assertRaises(archive.ArchiveError):
                    archive.import_project(self.dst, self.dst_root, path)

    def test_a_link_entry_is_refused(self) -> None:
        path = self.zip.parent / "link.zip"
        with zipfile.ZipFile(path, "w") as handle:
            handle.writestr("manifest.json", _manifest())
            info = zipfile.ZipInfo("cache/linked.org")
            info.external_attr = (0o120777 & 0xFFFF) << 16
            handle.writestr(info, "/etc/passwd")
        with self.assertRaises(archive.ArchiveError):
            archive.import_project(self.dst, self.dst_root, path)

    def test_entries_that_are_not_explanation_files_are_ignored(self) -> None:
        path = self.zip.parent / "extra.zip"
        with zipfile.ZipFile(path, "w") as handle:
            handle.writestr("manifest.json", _manifest())
            handle.writestr("cache/notes.txt", "hello")
            handle.writestr("README.md", "hello")

        imported = archive.import_project(self.dst, self.dst_root, path)

        self.assertEqual(imported.explanations, 0)
        self.assertTrue(any("not saved explanations" in message for message in imported.warnings))

    def test_a_store_answer_whose_diagram_name_escapes_the_folder_is_left_out(self) -> None:
        commit_src = self.src.commit_folder(self.src_root, COMMIT)
        store = Document(file="Changed files", project=self.src_root, changed_files=[], changed_answers=[ChangedAnswer(
            title="Bad", question="Bad?", answer="x", file="../../escape.mmd", created_at="2026-12-18T09:00:00+00:00")])
        self.src.put(commit_src / STORE_NAME, render(store))
        archive.export_project(self.src, self.src_root, self.zip, when=WHEN)
        commit_dst = self.dst.commit_folder(self.dst_root, COMMIT)
        self.dst.put(commit_dst / STORE_NAME, render(Document(file="Changed files", project=self.dst_root,
                                                              changed_files=[])))

        imported = archive.import_project(self.dst, self.dst_root, self.zip)

        self.assertEqual(imported.answers, 0)
        self.assertFalse((commit_dst.parent / "escape.mmd").exists())
        self.assertTrue(any("escape" in message for message in imported.warnings))

    def test_a_document_in_the_wrong_folder_is_skipped(self) -> None:
        path, key, parts = explanation(self.src, self.src_root, FILE, BLOB)
        moved = self.src.explanation_folder(self.src_root, "lib/other.py", BLOB)
        moved.mkdir(parents=True)
        (moved / path.name).write_text(path.read_text(encoding="utf-8"), encoding="utf-8")
        archive.export_project(self.src, self.src_root, self.zip, when=WHEN)

        imported = archive.import_project(self.dst, self.dst_root, self.zip)

        self.assertEqual(imported.skipped, 1)
        self.assertEqual(imported.explanations, 1)

    def test_key_parts_survive_a_round_trip_through_the_document_text(self) -> None:
        parts = {"task": "explain_block", "target": [3, 9], "symbol": "f", "prompt": "p"}
        doc = Document(file=FILE, project=self.src_root, key="0" * 64, key_parts=parts)
        self.assertEqual(parse(render(doc)).key_parts, parts)
        self.assertIsNone(parse(render(Document(file=FILE))).key_parts)


class HandlerTests(unittest.TestCase):
    """The engine messages that export and import: their replies and their errors."""

    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        base = Path(self._tmp.name).resolve()
        self.state = base / "state"
        self.state.mkdir()
        self.root = base / "proj"
        self.root.mkdir()
        self.cache = ExplanationCache(self.state / "cache")
        self.orchestrator = Orchestrator(make_config(self.state), SessionStore(self.state / "sessions.json"),
                                         self.cache, RequestRegistry())
        self.zip = base / "export.zip"

    def test_export_then_import_reports_counts(self) -> None:
        explanation(self.cache, str(self.root), FILE, BLOB)

        exported = self.orchestrator.handle_export_cache({"type": "export_cache", "project_root": str(self.root),
                                                          "path": str(self.zip)})
        self.assertEqual(exported["type"], "cache_exported")
        self.assertTrue(exported["written"])
        self.assertEqual(exported["explanations"], 1)

        other = self.state / "other-cache"
        other_orchestrator = Orchestrator(make_config(self.state), SessionStore(self.state / "s2.json"),
                                          ExplanationCache(other), RequestRegistry())
        imported = other_orchestrator.handle_import_cache({"type": "import_cache",
                                                           "project_root": str(self.root), "path": str(self.zip)})
        self.assertEqual(imported["type"], "cache_imported")
        self.assertEqual((imported["explanations"], imported["keys_rebuilt"]), (1, 1))

    def test_bad_arguments_and_bad_archives_are_reported_as_errors(self) -> None:
        handle = self.orchestrator.handle_export_cache
        self.assertEqual(handle({"project_root": "relative", "path": str(self.zip)})["code"], "bad_request")
        self.assertEqual(handle({"project_root": str(self.root), "path": "relative.zip"})["code"], "bad_request")
        self.assertEqual(handle({"project_root": str(self.root / "missing"), "path": str(self.zip)})["code"],
                         "bad_request")
        self.assertEqual(handle({"project_root": str(self.root), "path": str(self.root)})["code"], "bad_request")

        importer = self.orchestrator.handle_import_cache
        self.assertEqual(importer({"project_root": str(self.root), "path": str(self.zip)})["code"], "bad_request")
        self.zip.write_text("not a zip", encoding="utf-8")
        reply = importer({"project_root": str(self.root), "path": str(self.zip), "id": "r-1"})
        self.assertEqual(reply["code"], "bad_archive")
        self.assertEqual(reply["id"], "r-1")

    def test_the_server_routes_both_messages(self) -> None:
        import inspect

        from engine.server import EngineServer

        source = inspect.getsource(EngineServer._dispatch)
        self.assertIn('"export_cache"', source)
        self.assertIn('"import_cache"', source)



class EngineRoundTripTests(unittest.IsolatedAsyncioTestCase):
    """An explanation the engine made on one machine is found on another, with no Claude call."""

    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        base = Path(self._tmp.name).resolve()
        self.state_a = base / "state-a"
        self.state_b = base / "state-b"
        self.state_a.mkdir()
        self.state_b.mkdir()
        self.project_a = base / "laptop" / "proj"
        self.project_b = base / "desk" / "proj"
        self.project_a.mkdir(parents=True)
        self.project_b.mkdir(parents=True)
        self.source_a = make_project(self.project_a)
        self.source_b = make_project(self.project_b)  # the same content, so the same blob
        self.state_file = base / "fake_sessions.json"
        self.argv_log = base / "argv.log"
        self.zip = base / "export.zip"

    def _orchestrator(self, state: Path) -> Orchestrator:
        return Orchestrator(make_config(state), SessionStore(state / "sessions.json"),
                            ExplanationCache(state / "cache"), RequestRegistry())

    def _claude_calls(self) -> int:
        if not self.argv_log.exists():
            return 0
        return len(self.argv_log.read_text(encoding="utf-8").splitlines())

    async def test_block_and_file_explanations_are_cache_hits_on_the_other_machine(self) -> None:
        with EnvPatch(fake_env(self.state_file, self.argv_log)):
            here = self._orchestrator(self.state_a)
            await here.handle_explain(explain_message(self.project_a, self.source_a, task="explain_block",
                                                      target=(2, 2)), Collector(), "o")
            await here.handle_explain(explain_message(self.project_a, self.source_a), Collector(), "o")
            exported = here.handle_export_cache({"type": "export_cache", "project_root": str(self.project_a),
                                                 "path": str(self.zip)})
            self.assertTrue(exported["written"])

            there = self._orchestrator(self.state_b)
            imported = there.handle_import_cache({"type": "import_cache", "project_root": str(self.project_b),
                                                  "path": str(self.zip)})
            self.assertEqual((imported["explanations"], imported["keys_rebuilt"]), (2, 2), imported)

            calls_before = self._claude_calls()
            block, whole = Collector(), Collector()
            await there.handle_explain(explain_message(self.project_b, self.source_b, task="explain_block",
                                                       target=(2, 2), request_id="r-b"), block, "o")
            await there.handle_explain(explain_message(self.project_b, self.source_b, request_id="r-w"),
                                       whole, "o")

        self.assertEqual(self._claude_calls(), calls_before, "neither explanation calls Claude again")
        self.assertTrue(block.of_type("result")[0]["cache_hit"])
        self.assertTrue(whole.of_type("result")[0]["cache_hit"])


def _manifest() -> str:
    return json.dumps({"format": archive.FORMAT, "version": archive.FORMAT_VERSION})


if __name__ == "__main__":
    unittest.main()
