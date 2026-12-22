# Doom Code Reader – Engine Protocol (v1)

The Emacs frontend (`doom/code-reader/`) talks to the Python engine (`engine/`)
over a UNIX domain socket. This document is the contract between the two sides.

## Transport

- UNIX stream socket, path supplied by the frontend (`--socket`).
- Framing: one JSON object per line, UTF-8, terminated by `\n`.
- Full duplex and asynchronous. A client may send several requests without
  waiting. The engine answers each request with one or more events that carry
  the request `id`.
- Line numbers are **1-based** and match Emacs `line-number-at-pos` (absolute).
  A text is split with `text.split("\n")`, so a trailing newline produces one
  extra empty last line. `total_lines == len(content.split("\n"))`.

## Client → engine messages

### `ping`
```json
{"type": "ping"}
```
Reply: `pong` (see below).

### `explain`
```json
{
  "type": "explain",
  "id": "r-42",
  "view": "/abs/path/to/file.el",
  "task": "explain_file",
  "project_root": "/abs/project",
  "file": "/abs/project/lisp/foo.el",
  "language": "emacs-lisp",
  "content": "<entire buffer text, widened>",
  "target": {"start_line": 1, "end_line": 900},
  "point_line": 12,
  "symbol": null,
  "explain_language": "Vietnamese",
  "use_cache": true,
  "timeout": 180,
  "model": null
}
```

- `task`: one of `explain_file`, `explain_block`, `explain_function`.
  Other tasks are rejected with `bad_request` in v1.
  - `explain_file` explains the whole file. The engine uses lines `1..total_lines`
    and ignores the client's `target`. Files over 300 000 characters are rejected
    with `bad_request` (`details.reason == "file_too_large"`).
    The explanation is kept under the content of the file (its git blob id, the same
    on every branch and commit). With `use_cache` true and no explanation for that content
    yet, the nearest earlier version of the file that has one is the base: its sections whose
    lines are all unchanged keep their explanation, questions and detail, at their new line
    numbers. The lines that no kept section covers are explained again, in pieces of at most 60
    lines, as sections of their own. The result has `carried_from` (the base's blob id) and a
    warning, and its summary and lists are the base's. When less than half of the file survives,
    or more than six pieces would be explained, the whole file is explained as usual. With
    `use_cache` false the whole file is explained, and the base's questions and detail are kept
    on the lines that did not change.
  - `explain_section` and `explain_detail` are refused with `explanation_missing` when the
    explanation was made from other content than the request's: press `g` first.
  - `explain_block` and `explain_function` explain only `target`.
- `view`: identifies the explanation pane for the source buffer. A newer
  `explain` for the same `view` supersedes (cancels) the older active one.
- `file` must lie under `project_root` after `realpath`, otherwise `bad_request`.
- `target` must satisfy `1 <= start_line <= end_line <= total_lines` for
  `explain_block` and `explain_function`.
- `symbol` may be `null`. `model` may be `null` (CLI default).
- `use_cache: false` forces a fresh LLM call (used by "refresh").
- `timeout` is seconds. The engine clamps it to a sane maximum.

### `explain` with task `follow_up`

Asks one question about one section of a file, and keeps the answer with that section.

- `task`: `"follow_up"`.
- `question`: required, non-empty, at most 2000 characters. It is trimmed.
- `target`: `{start_line, end_line}` of the section the question is about. It must lie inside the file.
- `view`: use an id of its own, for example `"<file>#chat-<id>"`. The engine supersedes an older request with the same view id, so a question must not reuse the explanation's view id.
- `explanation_key`: required. The `explanation_key` of the `explain` result that the section belongs to. The answer is added to that explanation.
- `use_cache` is ignored. Each question is a new model call.

The engine runs the question in the same Claude session as the explanation for the same language, so the answer can build on it. The answer comes back as a `result` event with `task: "follow_up"`, carrying `question`, `answer` (non-empty, at most 6000 characters), `target`, `created_at`, `explanation_key`, `cache_path`, `diagrams`, `document`, `sections`, `session_id`, `session_resumed`, `cost_usd` and `duration_ms`. `document` is the whole explanation, with the answer nested under its section (see [Explanation documents](#explanation-documents)).

Answers are kept in the explanation's document, under the section they are about. A full explanation (`use_cache` false) keeps the answers for the same lines. If the explanation is no longer cached, or has no section for `target`, the request fails with `explanation_missing`, and no model call is made.

A question can ask for a diagram. The answer then comes with `diagrams`, which is empty for an answer without one (see [Diagrams in answers](#diagrams-in-answers)).

### `explain` with task `follow_up_line`

Asks one question about one line of a section, and keeps the answer under that line's detail entry.

- `task`: `"follow_up_line"`. `question` is as for `follow_up`.
- `line`: required, an integer. It must lie inside `target`, and that line must hold code (not be blank).
- `target`: `{start_line, end_line}` of the section the line belongs to, as the explanation has it.
- `explanation_key` and `view` are as for `follow_up`. `use_cache` is ignored.

The prompt gives the model the line, its code, and the line's detail explanation if there is one, so the answer adds to it. The result is a `result` event with `task: "follow_up_line"` and `line`, with the same fields as `follow_up`, including `diagrams`. `document` holds the answer as plain indented text under the line's item (not a heading, so it never folds away the items after it). Where the line has no item, the question is written at the top level of the detail explanation. If the line is blank or outside the section, the request fails with `bad_request` before any model call.

### `explain` with task `explain_section`

Explains one section again, on its own lines, and makes that the section's explanation.

- `task`: `"explain_section"`. `target` is the section's `{start_line, end_line}`, inside the file.
- `explanation_key`: required, as for a follow-up.
- `view`: use an id of its own, for example `"<file>#refresh-<id>"`, so the request does not supersede the explanation.
- `use_cache` is ignored. The call is always made.

The result is a `result` event with `task: "explain_section"`, carrying `explanation` (non-empty, at most 3000 characters), `target`, `created_at`, `explanation_key`, `document`, `sections` and the usual session and cost fields. The engine rewrites the explanation: the section's text is replaced, the questions asked about the section are removed (and their diagram files with them, unless the explanation still links to them), and the section carries `refreshed_at`. A full explanation (`use_cache` false) replaces that text again.

### `explain` with task `delete_question`

Removes one question from its section, in the explanation and in its file. No model
call is made.

- `task`: `"delete_question"`. `target` is the question's section `{start_line, end_line}`.
- `explanation_key`: required, as for a follow-up.
- `question_at`: required. The question's `created_at` time, which identifies it.
- `view`: use an id of its own, for example `"<file>#delete-<id>"`.

The result is a `result` event with `task: "delete_question"`, carrying `explanation_key`,
`question_at`, `cache_path`, `document` and `sections`. The diagram files of the question are removed too, unless the explanation still links to them. If the explanation is not cached,
or the question is no longer in the section, the request fails with `explanation_missing`,
and nothing is written.

### `explain` with task `summarize_questions`

Replaces several questions about one section, or about one line of it, with one question and one
answer. The originals are removed from the explanation and its file. Claude is called once, in a
session of its own, and writes the summary from the questions and answers as they are stored. The
prompt asks it not to search the code.

- `task`: `"summarize_questions"`. `target` is the section `{start_line, end_line}`.
- `explanation_key`: required, as for a follow-up.
- `line`: optional. When it is given, it is a line of the target, and the questions about that line are
  summarised. When it is absent, the questions about the whole section are.
- `content`: the file's text, as for a follow-up, because the target is read from it.
- `view`: use an id of its own, for example `"<file>#summary-<id>"`.

The request fails with `bad_request` when there are fewer than two such questions, or when their text
is longer than 40000 characters. It fails with `explanation_missing` when the explanation or its section
is no longer cached, and with `invalid_response` when Claude returns no question or no answer. Nothing is
written in any of these cases.

The result is a `result` event with `task: "summarize_questions"`, carrying `explanation_key`, `line`,
`question` (one line, at most 300 characters), `answer` (at most 12000 characters), `created_at`,
`removed` (the number of questions replaced), `cache_path`, `document` and `sections`. The summary takes
the place of the first question it replaces. The diagrams that the originals show are kept: the summary's
answer links them, and the questions asked about those diagrams stay under them. The summary keeps the
line of its questions, so a full refresh carries it over.

### `explain` with task `explain_detail`

Adds a line-by-line explanation to every lines group of an explanation.

- `task`: `"explain_detail"`. `target` is ignored: the whole file is used, as for `explain_file`.
- `explanation_key`: required, as for a follow-up.
- `view`: use an id of its own, for example `"<file>#detail-<id>"`, so the request does not supersede the explanation.
- `use_cache` is ignored. The calls are always made.

Each entry is an explanation of exactly two sentences: the decision behind the line, then what would happen without it. Each call also gets the lines group's saved explanation as context. The model may read and search other files in the project (Read, Grep, Glob) to find the reason a line is there.

Each lines group is cut into pieces of at most 40 lines, and each piece is one model call. Three calls run at a time, and each starts a new Claude session, so none of them adds to the session that answers questions. If one piece fails, the request fails and nothing is stored.

The result is a `result` event with `task: "explain_detail"`, carrying `explanation_key`, `cache_path`, `document` and `sections`, where each section has its `detail`. Every group of the file gets a new detail. Questions and the rest of the explanation are kept. `cost_usd` is the total of the calls, or `null`. If the explanation is not cached, the request fails with `explanation_missing` and no model call is made. An answer without a `lines` list fails with `invalid_response`.

### `explain` with task `explain_detail_section`

Adds a line-by-line explanation to one lines group only: the highlighted section.

- `task`: `"explain_detail_section"`. `target` is required, and it must be exactly the lines of the section as the explanation has them (`source_start` to `source_end`). `content` is the whole file, as for `explain_detail`.
- `explanation_key`, `view` and `use_cache` are as for `explain_detail`.

Only that group's pieces are explained, so one request is one model call for a section of up to 40 lines. The other sections keep their details. The result is a `result` event with `task: "explain_detail_section"`, with the same fields as `explain_detail`. If the explanation has no section with exactly that target, the request fails with `explanation_missing` and no model call is made.

### `explain` with task `changed_files`

Works out the files that the branch changed, compared with the repository's main branch, and stores them in the explanation as its `Changed files` group. No model is called.

- `task`: `"changed_files"`. `explanation_key` is required, and `view` is as for `explain_detail`. `content` is sent empty and `target` is ignored, because the source is not read.

The branch is compared with the main branch the way a pull request is: the committed changes since the branch left it, deleted files left out, paths relative to the project root. The main branch is the remote's default (`origin/HEAD`), else a local `main` or `master`. The result is a `result` event with `task: "changed_files"`, carrying `explanation_key`, `cache_path`, `document` and `sections`. If the explanation is not cached, the request fails with `explanation_missing`. If git cannot make the comparison, the result is still sent, without the group, and with a `changed_files` warning.

The list and its answers describe a commit, so they are kept in the store `changed_files.org` in that commit's folder (`cache/<project folder>/commits/<sha>/changed_files.org`). A whole-file explanation takes the list from the store, and git is asked only when the store has no list. `changed_files` works the list out again and saves it to the store. An explanation takes the store's list and answers whenever its group is worked out (a new whole-file explanation, a full refresh, `explain_detail`, or `changed_files`), and whenever it is opened (`sync_changed`). Each answer's diagram is copied into the explanation's folder, under a free name, and its link is changed to match. A copy that is already there keeps its name. An answer whose diagram file is missing from the store is left out. When the store is missing, it is made again from the answers of the explanations recorded at that commit.

### `explain` with task `sync_changed`

Brings a saved whole-file explanation's `* Changed files` group up to date with the store, which is the single source of truth. No model is called, and the source is not read. The client sends it when it shows a saved explanation, and a whole-file `explain` served from the cache also syncs before it answers, so the list and its answers are those the store holds now.

- `task`: `"sync_changed"`. `explanation_key` is required. `content` is sent empty and `target` is ignored.

The explanation takes the store's list and answers, with their diagrams copied in as for `changed_files`. Git is asked only when the store has no list. When git cannot work the list out and the store has none, the explanation is left as it is. The file is written only when its text changed.

The result is a `result` event with `task: "sync_changed"`, carrying `explanation_key`, `cache_path`, `document` and `sections`. An explanation that is not a whole-file one, or has no sections, comes back unchanged. If the explanation is not cached, the request fails with `explanation_missing`.

### `explain` with task `changed_question`

Answers a question about the whole change, from the files the branch changed. The answer goes under the `* Changed files` group, in its `** Diagrams` heading. Each diagram gets its own `***` heading, with the answer's text under the first one. An answer without a diagram gets one entry, headed by the question. No section is changed.

- `task`: `"changed_question"`. `explanation_key` and `question` are required. `content` is sent empty and `target` is ignored, because the source is not read. The model is given the list of changed files and the question, and it may read the project's files with its read-only tools.
- The first diagram is always the flow of the change, whatever the question asks. It is a `sequenceDiagram` (the engine adds `autonumber`, so its messages are numbered in run order) or a `flowchart` whose arrows each start their label with a step number and a period. It shows the callers of the changed code on the left, the changed files in the middle, and the external services it calls on the right. It must number and link at least one changed file. If it breaks these rules, the model is asked once more with the rule it broke (`retry_note`). If the second answer breaks them too, no diagram is kept and the answer ends with a note saying why. An arrow into or out of a screen file (`.tsx`, `.jsx`, `.html`, `.vue`), or out of a box for one, names the button, dialog or page it shows in quotes, or says `page load` or `no button`. Each quoted text must be in the project. When the second answer still lacks this, the diagram is kept and the answer ends with `Some diagram details are missing: ...`.
- The model may return up to three diagrams. Each is stored beside the store, `changed_files.org`, and then copied into the explanation, as in a follow-up. Each diagram's boxes for changed files are numbered, and each numbered box links to its file at line 1 (no symbol is needed). A link to a file the branch did not change is dropped, with its number. The reader types the number to open the file.

The result is a `result` event with `task: "changed_question"`, carrying `explanation_key`, `cache_path`, `document`, `sections`, `question`, `answer`, `created_at` and `diagrams` (the `file` and `title` of each stored diagram, as in a follow-up). A non-empty `diagrams` means the reader's files should be folded again. If the explanation is not cached, the request fails with `explanation_missing`. The same happens when the list has not been worked out yet (`changed_files` or a whole-file detail first), and then no model is called.

### `explain` with task `delete_changed_answer`

Removes one answer from under the `* Changed files` group, and its diagram's file. No model is called. The answer is found by its `question_at` (its CREATED time) and by `diagram` (its diagram's file name, such as `checkout-url.mmd`), which is left out for an answer without a diagram. The answer is removed from the store first, and then from this explanation. The same answer is removed from the project's other explanations, with its copied diagram files, so that none of them brings it back. A diagram's file is removed when no answer still links to it.

- `task`: `"delete_changed_answer"`. `explanation_key` and `question_at` are required. `content` is sent empty and `target` is ignored.

The result is a `result` event with `task: "delete_changed_answer"`, carrying `explanation_key`, `cache_path`, `document` and `sections`. If no answer matches, the request fails with `explanation_missing` and nothing is written.

### `explain` with task `delete_diagram_question`

Removes one question about a diagram from under the diagram's node. No model call is made.
The question is found by its `question_at` (its CREATED time) and by `diagram` (the diagram's
file name, such as `checkout-url.mmd`). A question under a section question is removed from the
explanation. A question under an answer of the `* Changed files` group is removed from the
project's store first, and then from this explanation. The diagram file stays, because the node
still shows it.

- `task`: `"delete_diagram_question"`. `explanation_key`, `question_at` and `diagram` are required. `content` is sent empty and `target` is ignored.

The result is a `result` event with `task: "delete_diagram_question"`, carrying `explanation_key`, `question_at`, `cache_path`, `document` and `sections`. If the explanation has no such question under the diagram, the request fails with `explanation_missing` and nothing is written.

### `explain` with task `modify_diagram`

Changes one diagram of an explanation, as the reader asks, and records the question in the
explanation.

- `task`: `"modify_diagram"`. `question` (required, at most 2000 characters) is the change asked for.
  `diagram` (required) is the diagram's file name, such as `checkout-url.mmd`. It must match
  `[A-Za-z0-9][A-Za-z0-9-]*\.mmd`, so it names a file in the explanation's folder and nothing else.
- `explanation_key`: required. `target` may be any lines of the file: the engine uses the section
  whose question or answer links to the diagram. `view`: use an id of its own, for example
  `"<file>#change-<id>"`, so the request does not supersede the explanation.
- The request fails with `explanation_missing` when the explanation is not cached, when no section
  links to the diagram, or when the diagram file is missing. Nothing is written in those cases.
- Claude is asked with the current diagram (its jump lines are taken out), its code links, and the
  question. It answers with `answer` and `diagrams`, as for a follow-up question.
- If the answer gives one valid diagram, its links are checked as for any diagram, and the file is
  rewritten in place under the same name. The file it replaces is kept beside it as
  `<name>.previous.mmd`. If the answer gives no valid diagram, the file is left as it was.
- A diagram under the `* Changed files` group is changed in the store first, as a question is. The store's file is rewritten and its `<name>.previous.mmd` kept, and this explanation takes the change from the store. The changed diagram must follow the flow rules of `changed_question` (a sequence diagram or a flowchart with step numbers, linking a changed file). When it does not, the model is asked once more; if the second answer still breaks them, the file is left as it was and the answer says why. Its links are kept too: a box whose label is unchanged and that gets no new link keeps the file, line and number it had. A box that names a file with no link, a link the project does not confirm, an arrow out of a screen that names no quoted button, dialog or page, or a quoted text the project does not hold, is reported to the model, which is asked once more. If the second answer still has such a gap, the diagram is kept and the answer ends with `Some diagram details are missing: ...`, naming the boxes, links or texts.
- Either way, the question and its answer are added under the section. A changed diagram is linked
  from the answer as `Diagram: [[file:NAME.mmd][TITLE]]`, like a new diagram.
- The result is a `result` event with `task: "modify_diagram"`, carrying `question`, `answer`,
  `target` (the section), `document`, `sections`, `diagrams` (as `{file, title}`, empty when the
  file was not changed), `cache_path`, and the usual session and cost fields.

### `cancel`
```json
{"type": "cancel", "id": "r-42"}
```
Reply: `cancel_ack` with `active` set to whether a matching request was running.
The cancelled request then emits `cancelled` with `reason: "client"`.

### `reset_session`
```json
{"type": "reset_session", "project_root": "/abs/project"}
```
Reply: `session_reset`. Forgets the Claude session for that project.

### `clear_cache`
```json
{"type": "clear_cache"}
```
Reply: `cache_cleared` with `removed`, the number of files deleted: explanations, diagram files, source texts, indexes, version lists and entries of earlier layouts.

### `export_cache`
```json
{"type": "export_cache", "id": "r-43", "project_root": "/abs/project", "path": "/abs/export.zip"}
```
Writes the saved explanations of the project to the zip file at `path` (see "Export archives" below). `path` must be absolute and its folder must exist. Nothing is written when the project has no saved explanations. The file is replaced in one step. `id` is optional and is echoed in an error.

Reply: `cache_exported`, or `error` with `bad_request`, `bad_archive` or `internal`.

### `import_cache`
```json
{"type": "import_cache", "id": "r-44", "project_root": "/abs/project", "path": "/abs/export.zip"}
```
Adds the explanations of the zip file at `path` to the saved explanations of `project_root` (see "Export archives" below). The file must exist. Nothing that the project already has is overwritten.

Reply: `cache_imported`, or `error` with `bad_request`, `bad_archive` or `internal`. An error leaves the files it has already written in place, so importing the same file again adds only what is still missing.

### `status`
```json
{"type": "status"}
```
Reply: `status`.

### `shutdown`
```json
{"type": "shutdown"}
```
Cancels active requests, replies `bye`, then the engine exits.

## Engine → client messages

### `pong`
```json
{"type": "pong", "protocol": 1, "engine_version": "0.1.0",
 "claude": {"path": "/Users/x/.local/bin/claude", "version": "2.1.330",
            "flags_ok": true, "missing_flags": []},
 "claude_error": null}
```
`claude` is `null` and `claude_error` is a string when the CLI cannot be found
or probed.

### `cancel_ack`
```json
{"type": "cancel_ack", "id": "r-42", "active": true}
```

### `progress`
```json
{"type": "progress", "id": "r-42",
 "phase": "queued | building_context | running | validating",
 "elapsed_ms": 1234, "output_chars": 560}
```
Emitted at most about twice per second while running. `output_chars` counts
streamed model output characters. It is zero before the first token.
A detail explanation (`explain_detail`) also sends `"steps": {"done": 2, "total": 9}`,
the number of its model calls that have finished and the number it makes in all.
A question answered through a model API sends `"steps": {"turns": 3, "tool_calls": 9}`,
the model turns taken and the reads and searches made so far.

### `result`
```json
{
  "type": "result",
  "id": "r-42",
  "view": "/abs/path/to/file.el",
  "task": "explain_file",
  "file": "lisp/foo.el",
  "snapshot_hash": "9f2c...full sha256 hex...",
  "cache_hit": false,
  "explain_language": "Vietnamese",
  "target": {"start_line": 12, "end_line": 12},
  "explanation_key": "5e0c…64 hex characters…",
  "document": "#+TITLE: lisp/foo.el\n#+STARTUP: overview\n…",
  "summary": "Tóm tắt ngắn...",
  "sections": [
    {"id": "9f2c1a0e-s1", "source_start": 12, "source_end": 12,
     "title": "Gán giá trị", "explanation": "..."}
  ],
  "dependencies": ["..."],
  "data_flow": ["..."],
  "notes": ["..."],
  "warnings": [{"code": "range_out_of_bounds", "message": "...", "section_id": null}],
  "session_id": "e3b5...",
  "session_resumed": false,
  "cost_usd": 0.0011,
  "duration_ms": 4321
}
```

- Section ids are `"<snapshot_hash[:8]>-s<n>"`, stable for a given snapshot.
- Every section already passed validation: integers, `1 <= source_start <= source_end <= total_lines`,
  sorted by `source_start`. Invalid sections are dropped and listed in `warnings`.
- **Sections may overlap** (layered explanations) and **may fall outside the target**
  (related context). Neither is reported as a warning. For "which section contains
  line N", prefer the containing section with the smallest span, and break ties by the
  lower `source_start`.
- Warning codes: `range_out_of_bounds`, `invalid_section`, `empty_explanation`,
  `no_valid_sections`, `context_truncated`. Warnings are informational. Show them, but
  the result is still usable.
- `session_id`, `cost_usd` may be `null` on cache hits.
- `session_resumed` is `true` when the Claude call continued an existing session
  (`--resume`), and `false` when it started a new one. It is `null` on cache hits.
- `document` is the whole explanation as Org-mode text, the form it is cached in. The
  frontend shows it as it is. See [Explanation documents](#explanation-documents).
- `cache_path` is the file the explanation is stored in, as an absolute path, or `null`
  when the explanation has no sections and so is not stored.
- `explanation_key` is the cache key of that document. Send it back with a follow-up
  or a section refresh.
- Each section in `sections` carries `followups`, its questions as
  `{question, answer, created_at, line}`, where `line` is `null` for a question about the
  section, and `refreshed_at`, which is `null` unless the
  section was refreshed. It also carries `detail`, the line-by-line explanation as
  `{line, explanation}` items, which is empty until a detail explanation is asked for.
  The code is not sent: the source pane shows it beside the explanation.

### `error`
```json
{"type": "error", "id": "r-42", "code": "claude_timeout",
 "message": "Claude did not finish within 180s", "retryable": true,
 "details": {}}
```
`id` may be `null` for protocol-level problems. Codes:

| code              | meaning                                                  | retryable |
|-------------------|----------------------------------------------------------|-----------|
| `bad_request`     | malformed or invalid message (file outside project, bad range, unknown task) | no |
| `claude_not_found`| the `claude` binary could not be located                  | no        |
| `claude_timeout`  | the CLI exceeded `timeout`                               | yes       |
| `claude_failed`   | the CLI exited non-zero or reported `is_error`           | yes       |
| `invalid_response`| the CLI output did not match the expected schema         | yes       |
| `explanation_missing` | a follow-up, section refresh, deletion or detail explanation names an explanation that is not cached, or a section the explanation does not have | no |
| `bad_archive`     | an import file is not a code reader archive, or holds an entry that is not allowed (a path outside the project folder, a link, a duplicate, or a size over the limit) | no |
| `internal`        | unexpected engine bug (details in the engine log)        | no        |

### `cancelled`
```json
{"type": "cancelled", "id": "r-42", "reason": "client | superseded | shutdown"}
```

### `session_reset`, `cache_cleared`, `cache_exported`, `cache_imported`, `status`, `bye`
```json
{"type": "session_reset", "project_root": "/abs/project", "had_session": true}
{"type": "cache_cleared", "removed": 7}
{"type": "cache_exported", "project_root": "/abs/project", "path": "/abs/export.zip",
 "explanations": 12, "diagrams": 5, "written": true}
{"type": "cache_imported", "project_root": "/abs/project", "path": "/abs/export.zip",
 "explanations": 10, "present": 2, "skipped": 0, "keys_rebuilt": 8, "keys_kept": 2,
 "diagrams": 6, "answers": 1, "warnings": []}
{"type": "status", "engine_version": "0.1.0",
 "active": [{"id": "r-42", "view": "...", "task": "explain_file", "phase": "running"}],
 "sessions": [{"project_root": "/abs/project", "session_id": "e3b5...", "started": true}],
 "cache_entries": 7}
{"type": "bye"}
```

## Explanation documents

An explanation is one Org-mode document. It is the cache entry on disk, and the
`document` field of a result. The writer and reader are `engine/org.py`:

- `#+TITLE:` names the file, `#+PROJECT:` the project root, `#+KEY:` the full cache key,
  and `#+MODEL:` the model the request asked for (`default` when none). The client reads
  the file in the cache directly, and checks the model before showing it.
- `#+KEY_PARTS:` is one line of JSON: the inputs the key was computed from (task, target,
  symbol, language, model, project root, file, prompt fingerprint, blob and context version).
  It is written only for an explanation made after the export feature was added. An import
  rebuilds the key from it for the new project root (see "Export archives"). The client hides
  the line.
- `* Summary` comes first, then one heading per section in file order:
  `* Lines A–B · title`. Then `* Dependencies`, `* Data flow`, `* Changed files`, `* Notes` and
  `* Warnings`, each present only when it has items. `* Changed files` is present once it has been
  worked out, even with no items, and its drawer has `:BASE:`, the main branch's name. Each file is
  `  - NAME`, its file name, with its full path from the project root nested under it as
  `    - PATH`. An item with no path nested under it is the path itself, as an explanation written
  before the names were shown has it. The answers to questions about the change follow the list,
  under `** Diagrams`. Each answer is a `*** ` heading with `:KIND: changed_answer`, `:QUESTION:`,
  `:DIAGRAM:` (for a diagram, its file name) and `:CREATED:`. Its body is the answer's text, with the
  diagram's link line under it.
- Each heading has a property drawer. A section's drawer has `:KIND: section`,
  `:SECTION_ID:` and `:LINES: A-B`, plus `:REFRESHED:` after a section refresh.
- A question about the section is a `** Question: ...` heading under its section, with `:KIND: question`
  and `:CREATED:`. Its answer is the body.
- A question about a line is text under that line's item, indented by four spaces:
  `Question about line N (asked CREATED, FINGERPRINT): text`, then an `:ANSWER:` drawer
  whose answer is indented by six, and `:END:`. The drawer lets TAB fold the answer. It is
  not a heading, because a heading would fold away the items after it.
- A detail explanation is a `** Detail explanation` subsection under its section, with
  `:KIND: detail`, written before the questions. Each line of code is an item,
  `  - LINE`, with its explanation indented on the next line. The code is not written, so
  the explanation is read next to the source. Blank lines have no item. A line the model
  did not explain says so in its explanation. The drawer also has `:FINGERPRINT:`, a short
  hash of the lines the detail was made from, which a refresh checks before it keeps the
  detail. An explanation saved by an earlier version may still have `  - LINE · code`
  items. They are read, but they have no fingerprint, so a full refresh drops that detail
  and it has to be asked for again.
- Body text is indented by two spaces, so text from the model cannot start a heading
  or a drawer.

## Export archives

`export_cache` and `import_cache` move the saved explanations of one project between machines.
An archive is a zip file with:

- `manifest.json`: `format` (`code-reader-cache`), `version` (1), the engine version, the
  project's folder name, the root it was exported from (`source_root`), the export time and the counts.
- `cache/<path>`: the project's folder in the cache, with the same relative paths. The kinds
  are explanation documents, diagrams (`.mmd`, including `<name>.previous.mmd`), `source.txt`,
  the Changed files store and commit index of each commit (`commits/<commit>/`), and each
  file's `.versions.json`. Rendered pictures and Claude sessions are not included.

Anything else in the zip is ignored and counted. A name with a `..` part, an absolute name, a
backslash, a link, or an entry that appears twice makes the whole archive refused (`bad_archive`).

On import, the project folder is computed from the destination project root, and each document is
rewritten for it:

- `#+PROJECT:` is set to the destination root.
- Absolute paths in the body text of documents, diagrams and stores are changed from the old root
  (the exported root, or a root a document recorded) to the destination root. A root matches only
  as a whole path, so `/a/proj` does not change `/a/proj-2`. The header lines are not changed.
- With `#+KEY_PARTS:`, the key is rebuilt from the stored inputs with the destination root in place
  of the old one, and the file is renamed to the new key's first eight characters. The stored
  inputs must give the stored key, or the key is kept.
- Without `#+KEY_PARTS:` (an explanation made before it was recorded), the key and file name are
  kept. The explanation is found by its folder and content, and by its header key, so it can be
  read and questioned, but a block or function explanation of the same code is asked again.
- A document that already exists under the same name is left alone (`present`). A diagram name that
  the project uses for other text gets a new name, and the links to it follow.
- A Changed files store that the project lacks is written as it is. One that it has keeps its own
  list, and gains the answers it lacks, with their diagrams. Commit indexes and version lists are
  merged, with the project's entries kept first.

`skipped` counts documents that could not be imported (not readable, or not matching their folder or
key). `warnings` says why, for the first few. Import checks the whole archive before it writes.

Files are stored under `cache/<project folder>/<file path in the project>/<blob>/`, as
`<scope>-<language>-<8 key chars>.org`, where the scope is `whole-file` or `lines-A-B`. The
blob is git's id of the file's content (the same on every branch and commit), and the folder
also holds `source.txt`, the content itself. A lookup finds the file by its name, then checks
the `#+KEY:` line. Entries written in earlier layouts (JSON, hash-named folders, or explanations
directly in a file's folder) are never read. `clear_cache` removes them.

### Diagrams in answers

A follow-up answer may come with Mermaid diagrams. Each one is stored as a file in the same
folder as the explanation, and the answer links to it. The document holds the link, never the
diagram:

- The answer's body ends with one line per diagram:
  `Diagram: [[file:NAME.mmd][TITLE]]`. Square brackets are removed from TITLE, which is at most
  120 characters.
- `NAME` is made of letters, digits and hyphens, at most 40 characters, with a `.mmd` suffix.
  A name that is already in the folder gets `-2`, `-3` and so on, after its first 40 characters.
- The result's `diagrams` lists the answer's files as `{file, title}`, at most three.
- A diagram is kept only when its source starts with a known Mermaid type (`sequenceDiagram`,
  `flowchart`, `graph`, `classDiagram`, `stateDiagram`, `erDiagram` and so on, after any `%%`
  lines). A code fence around the source is removed. Anything else is dropped, and the answer
  is kept without a link to it.
- A diagram may have `links`, at most 30. Each link is `{element, file, line, symbol, number}`: an element
  of the diagram (a participant's display name or alias, a message's text, or a flowchart node id),
  the file relative to the project root, the line counted from 1, and an identifier that must be
  written on that line. The engine keeps a link only when the element is in the Mermaid source (as
  a whole word, for an identifier), the file is inside the project root after `realpath`, and the
  line holds the symbol. A file over 2 MB is not read, so its links are dropped.
- The kept links are written after the Mermaid source, one comment line each, for example
  `%% jump {"element":"Caller","file":"lisp/sample.el","line":1}`. Mermaid ignores comment lines,
  so the diagram is drawn as it was. The symbol is checked but not written. The number is written.
- The `number` is the number that the diagram shows in the element's label, as `[number]`, on the
  same line as the element. It is from 1 to 99, and each number is used by one link in a diagram.
  The reader types it to open the link's code. Links that share a number share their file and
  line, because a number names one place in the code. The element is stored without its number.
- Every arrow into a linked participant gets a link. When the answer gave the arrow none of its
  own, the engine links it to the line of the participant it goes into, with that participant's
  number, and marks the jump line `"approximate":true`. The arrow's label in the Mermaid source
  takes that number. The engine checks links before this step, so only checked links are used.
- A number in a label that no link uses is taken off the label, so the diagram shows only numbers
  that open something.
- If the answer cannot be stored, the diagram files written for it are removed.
- A diagram file is removed when the explanation no longer links to it: when its question is
  deleted, when its section is refreshed, or when the explanation is regenerated. Other diagram
  files are kept.

The Emacs client renders a diagram from its file when the reader asks, with the Mermaid CLI, and
renders it again as SVG for the positions of its parts. A click on a part opens its linked file
at the linked line, which may be another file of the project. The engine does not render a
diagram, and it does not check its syntax.

## Lifecycle notes for the frontend

- The engine is started by Emacs (`python3 -m engine --socket PATH ...`). The
  frontend connects, retrying briefly until the socket exists.
- The engine exits after an idle period with no connected clients
  (`--idle-timeout`). The frontend must reconnect (and restart the engine if
  needed) on the next command.
- Ignore events whose `id` no longer matches the pending request for that
  view. This prevents late results from overwriting newer ones.
- Only the `result` event contains explanation content. `progress` is for
  the status line.
