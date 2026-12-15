# Architecture: Org-mode Code Reader

Design for [PR #2](https://github.com/dangnm/w_d_emacs_dotfiles/pull/2), `doom_code_reader_org_mode` into `main`.
It describes the code committed as `342138f`, which matches the working tree.

This is not the user manual (see [README.md](README.md)) or the wire contract (see [PROTOCOL.md](PROTOCOL.md)).
It explains how the parts fit, why they are split this way, and what a reviewer should check.

---

## 1. What the PR does

- Replaces the JSON explanation cache and the Emacs-side section rendering with **one Org-mode document per explanation**. The right pane is an `org-mode` buffer, and the cache file is that same text.
- Questions asked about a section, and section refreshes, are stored **inside that document** as nested headings. The engine writes them. Emacs displays them.
- Opening a file reads a **saved explanation directly from disk**, so the Python engine does not start when an explanation already exists.
- The cache is **browsable**: `cache/<project>-<hash>/<file path>/<scope>-<language>-<key8>.org`.
- New commands: `p` copies the cache path, `d` deletes a question through the engine. `g` and `M-x code-reader-clear-cache` ask for confirmation first.
- Cursor and scroll sync rules are reworked. Fold state, cursor position and the key table are kept across redraws.

Size: 26 files, about 3,600 lines added and about 400 removed. Tests: 123 Python, 82 ERT.

## 2. Goals and non-goals

**Goals**

- Explain a whole file in one Claude call, not per line. The reader scrolls, and the explanation follows.
- Keep explanations readable and foldable.
- A saved explanation lasts until the reader asks to regenerate it (`g`).
- Claude is read-only. Emacs never writes explanation files; only the engine does.
- Start the engine only when Claude is needed, or when the engine must change a file.

**Non-goals for this PR**

- Migrating the old JSON or hash-folder caches (they are ignored and cleared).
- Checking prompt versions when a saved explanation is opened (see §13).
- Phase 2 features (tree-sitter, LSP).
- Verifying the GUI automatically. The batch tests cannot measure what is on screen (see §12).

## 3. System overview

```
 Emacs (doom/code-reader/*.el)                       Python engine (engine/)
 +------------------------------------+  UNIX socket  +---------------------------------------+
 | layout, org-mode explanation pane  |<--- NDJSON -->| server.py -> requests.py (registry)   |
 | question box, key table, sync      |               |   -> orchestrator.py                  |
 | transport (start, connect, retry)  |               |        models/  request, response    |
 | cache reader: saved explanation    |               |        context/ numbered snapshot    |
 +-----------------+------------------+               |        prompts/ templates            |
                   | reads, no engine                |        claude/  cli, stream, session |
                   v                                 |        org.py   document format      |
 ~/.cache/doom-code-reader/cache/  <---- writes ------|        cache.py ExplanationCache     |
                                                     +-----------------+---------------------+
                                                                       | claude -p (read-only)
                                                                       v
                                                                 Claude Code CLI
```

The cache directory is the shared state. Emacs may read it without the engine. Only the engine writes it.

## 4. Components

### 4.1 Engine (Python; standard library only for the CLI backend)

The Claude CLI backend uses only the standard library. The model API backend
(`engine/api/`, README "Model APIs and Android") calls the providers over HTTPS with
the standard library, and is for devices where the CLI does not run. Both answer through
the same seam, `Orchestrator._call_model`, and return the same structured result.
The API backend has its own read-only tools (Read, Grep, Glob) with the same folder
rules, a loop that ends only on an answer that matches the task schema, and limits
on steps, tool calls and tokens.

| Module | Responsibility |
|---|---|
| `server.py` | asyncio UNIX server. NDJSON framing. Routes `explain`, `ping`, `cancel`, `reset_session`, `clear_cache`, `status`, `shutdown`. Exits after 30 minutes with no client. |
| `protocol.py` | Message constructors and the list of error codes. |
| `requests.py` | `RequestRegistry`. Active requests by id and view. A newer request for the same view supersedes the older one. |
| `models/request.py` | Validates every `explain` message: task, project root, file under the project (after `realpath`), target range, explanation key (64 hex, since it becomes a file name), size limits. |
| `models/response.py`, `schema.py` | Normalises Claude's structured output. Line numbers are checked against the snapshot, and text is capped. Holds the JSON schemas. |
| `context/collector.py` | Builds the numbered snapshot sent to Claude. `explain_file` sends the whole file (up to 300 000 characters). Other tasks send a window around the target. |
| `prompts/` | `base_system.md` (read-only charter, output language, Org formatting rule) and one template per task. The prompt fingerprint is part of the cache key. |
| `claude/cli.py` | Finds the `claude` binary, checks required flags, builds argv (read-only tools, `--restricted`, `dontAsk`, budget cap, `--effort low`, session flags). No shell. |
| `claude/stream_parser.py` | Reads `stream-json` output. Counts progress and extracts the result. |
| `claude/session.py` | `SessionStore`: one Claude session per (project root, explanation language), in `sessions.json`. Resumed with `--resume`. |
| `org.py` | The document format. `render()` is the only writer, `parse()` the only reader. Body text is indented, so model text cannot start a heading. |
| `cache.py` | `ExplanationCache`: folder layout, `locate()` by key prefix then full-key check, atomic `put()`, `count()`, `clear()`. Also writes and removes diagram files beside the documents. |
| `diagrams.py` | Mermaid diagrams in answers (§18): checks the source, makes the file name, writes the Org link line, checks the code links against the element names, writes the `%% jump` lines. Claude returns the source; the engine stores it. |
| `changed_files.py` | The Changed files list: the main branch's name, and the files the current branch changed since it left it (`git diff --diff-filter=d main...HEAD`, run in the project folder). Git makes it, not Claude. |
| `orchestrator.py` | Pipeline for `explain`, `follow_up`, `explain_section`, `delete_question`, and `changed_files`. Carries questions and the changed files over on full regeneration. Builds result messages. |

### 4.2 Emacs frontend (`doom/code-reader/`)

| Module | Responsibility |
|---|---|
| `code-reader.el` | Customisation group, autoloads, requires. |
| `code-reader-transport.el` | Starts the engine with `make-process`, connects over the UNIX socket with retries, encodes and decodes NDJSON, shuts down. |
| `code-reader-session.el` | `code-reader-view` struct (one per source buffer). Builds requests, dispatches events, applies results, shows saved explanations, handles deletion events. |
| `code-reader-cache.el` | Reads a saved whole-file explanation from disk without the engine. Computes folder and file names the same way the engine does. |
| `code-reader-ui.el` | Two-window layout. Explanation mode, derived from `org-mode`. Keymap, including evil motion state. Renders the document, restores folds and cursor anchors, indexes sections. |
| `code-reader-sync.el` | Scroll and cursor sync rules A to E, with idle-timer debounce and recursion guards (§9). |
| `code-reader-highlight.el` | Fringe bars and range marks. Pure section-lookup functions, unit-testable without buffers. |
| `code-reader-chat.el` | Question box in the bottom panel. Sends `follow_up`. |
| `code-reader-guide.el` | Key table in the bottom panel, and the rules for entering and leaving the explanation pane. |
| `code-reader-commands.el` | Interactive commands: open, explain, refresh (confirms), refresh section, delete question (confirms), copy cache path, clear cache (confirms), toggle, close, status, shutdown. |
| `code-reader-diagram.el` | Shows the diagram that an answer links to (`v`). Renders the file with `mmdc` in a process into the render folder, shows the picture in the explanation window, and restores the explanation on `q` (§18). Reads the `%% jump` links, builds the click map from the SVG render, and opens the linked file on a click (§8.9). |

## 5. The explanation document

The document is Org text. The same text is the cache file and the right pane.

```org
#+TITLE: lisp/sample.el
#+PROJECT: /Users/me/dotfiles
#+KEY: 9f0c...64 hex...
#+MODEL: default
#+STARTUP: overview
#+OPTIONS: ^:nil

* Summary
  :PROPERTIES:
  :KIND: summary
  :END:
  What the file is for.

* Lines 1-3 · Greet
  :PROPERTIES:
  :KIND: section
  :SECTION_ID: 9f0c1a2b-s1
  :LINES: 1-3
  :END:
  What these lines do.

** Question: why message?
   :PROPERTIES:
   :KIND: question
   :CREATED: 2026-11-22T10:00:00.000001+00:00
   :END:
   The answer, indented.

* Dependencies
  :PROPERTIES:
  :KIND: dependencies
  :END:
  - subr-x
```

Rules:

- Each heading has a property drawer with `:KIND:`. Sections also have `:SECTION_ID:` and `:LINES:`, and `:REFRESHED:` after a section refresh.
- Questions about a section are `**` headings nested under it. A question about one line is indented text under that line's detail item, with its answer in an `:ANSWER:` drawer that TAB can fold. It is not a heading, so folding it never hides the items after it. Their identity is `:CREATED:`, a microsecond timestamp.
- Section ids are `<snapshot hash, 8 chars>-s<n>`. They are stable for the life of the document.
- Body text is indented by two spaces. Model text therefore cannot create a heading, a drawer or a keyword.
- `* Changed files` sits between `Data flow` and `Notes`. It is absent (`None`) until a whole-file detail (`D`) or a `changed_files` request works it out, and it is then a list that may be empty. Its `:BASE:` drawer property names the main branch. Each file is an item with its file name, and the full path nested under it. `g` carries it over, because git makes it and not the model.
- Both sides read the format. The engine uses `org.py`. Emacs reads the same properties in `code-reader-cache.el`, with a small reader for headings and `:SECTION_ID:`.

## 6. Storage

```
~/.cache/doom-code-reader/cache/
└── dotfiles-ff7dbe/                          <project name>-<first 6 hex of sha256(root path)>
    └── packages/doom_code_reader/engine/
        └── protocol.py/                      source file, at its path in the project
            ├── whole-file-English-a1b2c3d4.org
            ├── checkout-url.mmd                 (a diagram an answer links to, §18)
            └── lines-12-20-English-9e8f7a6b.org
```

- **Scope:** `whole-file`, or `lines-A-B` for blocks and functions.
- **Key:** SHA-256 of canonical JSON of `context_version`, `task`, `target` (`whole_file` for `explain_file`), `symbol`, `explain_language`, `model`, `project_root`, `file`, and the prompt fingerprint (SHA-256 of `base_system.md` and the task template). The source text is not part of the key.
- **Lookup:** in the engine, take the file's folder, then match `*-<key8>.org`, then require `#+KEY:` to equal the full key. In Emacs, for whole-file explanations, take the newest `whole-file-<language>-*.org` whose `#+MODEL:` equals the model setting (a missing header counts as `default`).
- **Lifetime:** until `g`, `clear-cache`, or a manual delete. A prompt change takes effect on `g`, not on open (see §13).
- **Legacy:** JSON files and hash-folder entries are never read. `clear-cache` removes them.
- **Diagrams:** `<name>.mmd` files sit beside the documents (§18). They are removed with their question, when no document links to them, and by `clear-cache`. Rendered pictures are kept in `render/` under the state directory, which the engine never reads or writes.

## 7. Protocol summary

Explanation tasks go through `explain`:

| Task | Calls Claude | Changes the file | Needs key | Result carries |
|---|---|---|---|---|
| `explain_file`, `explain_block`, `explain_function` | Only on a cache miss | Writes the explanation | No | `document`, `sections`, `cache_path`, `explanation_key` |
| `follow_up` | Yes | Adds a question under its section | Yes | `answer`, `document`, `sections` |
| `follow_up_line` | Yes | Adds a question under one line's detail item | Yes | `answer`, `line`, `document`, `sections` |
| `explain_section` | Yes | Replaces the section text and removes its questions | Yes | `explanation`, `document`, `sections` |
| `delete_question` | **No** | Removes one question | Yes | `document`, `sections`, `cache_path` |

Other messages: `ping`/`pong`, `cancel`/`cancel_ack`, `reset_session`, `clear_cache`, `status`, `shutdown`/`bye`, `progress`, `cancelled`, `error`.

Error codes: `bad_request`, `claude_not_found`, `claude_timeout`, `claude_failed`, `invalid_response`, `explanation_missing`, `internal`.

`explanation_missing` covers a follow-up, refresh or deletion that names an explanation that is no longer cached, or a section or question that no longer exists. Nothing is written in that case.

## 8. Key flows

**8.1 Open a file (`SPC c r`)**
1. `code-reader-open` calls `code-reader-explain-file`, then `commands--explain`.
2. Emacs looks for a saved whole-file explanation (`code-reader-cache-find`).
3. If one is found, `code-reader-session-show-cached` sets the view to `explain_file` with status `cached`, then renders and places it. **The engine is not started.**
4. If none is found, the executables are checked, the panes open, and `session-explain` connects. That starts the engine. The engine misses the cache, calls Claude, stores the file, and returns the result.

**8.2 Regenerate (`g`)**
1. `y-or-n-p` asks first, naming the saved file.
2. `explain` with `use_cache=false`. Claude is asked again.
3. The new document replaces the file. Questions on lines that still match are carried over. Section refreshes are superseded.

**8.3 Ask a question (`a`, then RET in the box)**
1. `follow_up` for the highlighted section. The Claude session for the project and language is resumed.
2. The engine adds a `**` question under the section and returns the whole document.
3. Emacs re-renders. The section opens, with the new question visible and its answer folded.

**8.4 Refresh one section (`r`)**
1. `explain_section` for the highlighted section's lines.
2. The section text is replaced and its questions are removed. The rest of the document is unchanged.
3. No confirmation: only one section changes.

**8.5 Delete a question (`d`)**
1. Point must be on a `**` question heading or in its text, or on a question about a line (its first line or its answer). Otherwise the command refuses without asking.
2. `y-or-n-p` asks first, showing the question text.
3. `delete_question` removes the question in the engine, with no Claude call. The view re-renders with its anchors kept.

**8.6 Copy the cache path (`p`)**
The path goes to the kill ring and the clipboard, and the echo area shows it. Clipboard: the window-system selection in a GUI, or `pbcopy` in a terminal on macOS.

**8.7 Clear the cache (`M-x code-reader-clear-cache`)**
`y-or-n-p` asks first. The engine deletes every `.org`, `.mmd` and legacy `.json` file under the cache directory, then the folders left empty.

**8.8 Show a diagram (`v` on a line with a link)**
1. The answer's line holds `[[file:NAME.mmd][TITLE]]`. `v` takes the first such link on the line and resolves it in the folder of the saved explanation. A name that is not a diagram name, or a file that is missing, is refused.
2. `mmdc` renders the file into `render/<hash>.png`. The hash covers the source and the render arguments, so a picture that exists is reused without a process. Otherwise the CLI runs as a process with an argument array, and its output goes to a temporary file that is renamed on success.
3. The picture (or the CLI's message) is shown in a `code-reader-diagram-mode` buffer in the explanation's window. The explanation buffer is not touched, and the sync code ignores the window while it shows the diagram. A key table is shown in a strip under the picture, in the style of the explanation's key guide, when the window is tall enough. Zoom is a factor (1.0 fits the picture's width to the pane), kept in the buffer. The pixel size of the drawn picture is kept too, so panning with `h`, `j`, `k` and `l` sets the window's horizontal scroll (in columns) and vertical scroll (in pixels) and stops at the picture's edges.
4. `q` shows the explanation buffer again, with the point and window start saved in step 3.

**8.9 Click a part of the picture (`mouse-1` on the picture)**
1. `code-reader-diagram-click` reads the offset of the click inside the image (`posn-object-x-y`). The drawn size of the picture is known, so the offset is in the picture's own pixels at any zoom and pan.
2. After the picture is shown, `code-reader-diagram--load-map` reads the `%% jump` lines of the `.mmd` file, and renders the diagram as SVG into the render folder (`<hash>.svg`, once per source). `code-reader-diagram--build-map` parses that SVG with libxml, after making its HTML labels XML (`&nbsp;`, `<br>`). It collects the rectangles (participants, and the bounds of flowchart node groups after their `translate`), the message lines (`messageLine0`/`messageLine1`), the message labels (`messageText`), and the node groups (`flowchart-<id>-<n>`).
3. A link's shapes are the participant boxes that hold its label, the box of its message (the label and the nearest arrow), or its node box. `code-reader-diagram--link-at` takes the link whose shape is nearest the click, within 6 pixels, in the picture's own pixels.
4. `code-reader-diagram--jump` opens the linked file in the window left of the diagram (found with `window-in-direction`, or made by splitting), puts point on the line, and pulses it. The file is read with `find-file-noselect`, so it can be any project file. The diagram keeps the focus.

**8.11 Change a diagram by asking (`c` in the diagram view)**
1. `code-reader-diagram-change` takes the diagram's strip (the key table's window) and shows the question box there, with the diagram as its subject (`code-reader-chat-ask-diagram`). The box's header says which diagram it changes.
2. RET sends the question as a `modify_diagram` request (`code-reader-chat--send-change`), with the diagram's file name, the explanation key, and a view id of its own. The request's target is the whole file, which the engine does not need.
3. The engine (`_run_modify_diagram`) finds the section whose question links to the diagram (`_section_linking`), and reads the diagram file. It asks Claude with the diagram's source and its links (`_modify_values`, the `modify_diagram.md` prompt), and takes the answer's one diagram. That diagram is checked as any other (`_checked_links`, `complete_links`), and the file is rewritten under its own name, after the old one is kept as `<name>.previous.mmd`.
4. The question and answer are added under the section, and the result carries the diagram. The explanation's document is updated as for a follow-up.
5. The answer is routed back by request id: `code-reader-chat-handle-event` calls the subject's `:after` function, which draws the diagram again (`code-reader-diagram--reopen`), and restores the key table in the strip (`code-reader-diagram--show-keys`).

**8.12 Ask about a diagram (`a` in the diagram view)**
1. `code-reader-diagram-ask` shows the same question box as `c`, with the subject's `:kind` set to "question". RET sends a `diagram_question` request (`code-reader-chat--question-request`), with the same fields as the change request.
2. The engine (`_run_diagram_question`) finds where the diagram is shown (`_diagram_owner`): the section question whose answer links it, or the answer under the Changed files list whose diagram it is. It asks Claude with `_modify_values` and the `diagram_question.md` prompt, which asks for text only. The diagram file is never written.
3. For a section question, the answer goes into `Question.diagram_followups`, keyed by the diagram's file name. `org.render` writes it under the diagram's node: `*** Diagram: [[file:NAME][TITLE]]`, with the questions as `****` headings. For an answer under the list, the question is added to that answer in the list's store (`changed_store.save`), and then pulled into this explanation (`changed_store.pull`), so the store keeps it for the other explanations.
4. The result carries the explanation's document, and `code-reader-chat--on-diagram-answer` draws the explanation again from it. The diagram is not drawn again.
5. `org.parse` reads both layouts. A diagram link that sits in an answer's text, from before the node, is read as the answer's link, and the next write moves it into the node.

Under evil, the diagram opens in motion state, where `a` is bound to the ask. In visual and operator state evil reads `a` as the start of a text object, so the diagram binds its own `a` there too (`evil-define-key*` with `'(visual operator)`). The ask leaves those states before the question box opens, so no region stays highlighted. The test `code-reader-test-diagram-a-asks-in-visual-and-operator-state` runs only with evil on the load path.

**8.10 Open a part from the keyboard (type its number)**
1. Claude writes each linked part's number into its label, as `[n]`. The engine keeps a link only when `[n]` is on the line of its element, and each number is used once (`_numbered_on_line`, `_normalize_links`). The number is written as `"number"` in the `%% jump` line.
2. The links are read from the `.mmd` file when the picture is shown, before the SVG is measured, so the keys work without a click map.
3. Digits 0 to 9 call `code-reader-diagram-type-digit`, which adds the digit to `code-reader-diagram--typed`. A link opens at once when no longer number starts with what is typed. Otherwise the typed digits wait for the next digit or RET. `RET` calls `code-reader-diagram-open-typed`, and `DEL` calls `code-reader-diagram-delete-digit`. The header shows the digits typed.
4. The number opens through the same `code-reader-diagram--jump` as a click.

## 9. Scroll and cursor sync

| Rule | Trigger | Effect | Guard |
|---|---|---|---|
| **A** | Source scrolled, point not moved | Section at the middle of the source goes to the top of the explanation | Skipped when a cursor move caused the scroll, because C handles that case |
| **B** | Explanation scrolled | Source scrolls to the start of the section at the top. Point in the source does not move | Size-only changes are ignored |
| **C** | Point enters a different section | That section is highlighted and moved to the top of the explanation, even if it is already visible. If it has a detail explanation that is folded, the section and the detail are opened first | Debounced 0.1 s idle timer |
| **D** | RET or click in the explanation | Source point moves to the section, and its range is highlighted. On a detail line, the point goes to that source line alone and only it is marked | Mouse entry is excluded from the entry rule below |
| **E** | Point moves onto a detail line in the explanation | That detail line is highlighted, and only its source line is marked and shown in the middle of the source | Debounced idle timer, skipped when that line is already highlighted |

A detail line is one `  - N` entry of a section's `** Detail explanation`, with its explanation lines (`code-reader-ui-detail-entries`). When the cursor moves into a section that has a detail, `code-reader-ui-show-detail` opens the section and its detail if the detail is folded, so its lines are on screen. A section with no detail is left as it is. When the source point or the explanation point is on a detail line, that line is highlighted instead of the section, and A, B and C show it in the middle of the pane (`code-reader-sync--centre`), so the lines around it are in view. When a detail explanation arrives, the line under the source point is highlighted again, without moving the pane (`code-reader-sync-refresh-highlight`).

Also: entering the explanation from the source with a key puts the cursor on the highlighted section's heading, or on the highlighted detail line. If that place is out of view, the pane scrolls to it first. The key table is shown after the cursor is placed, so the next command does not hide it.

Guards: `code-reader-sync--syncing` (set while code moves a window), `sync-target` and `sync-detail-line` (the section and detail line last placed), and the recorded start and size of the pane after every programmatic change. Scroll events are debounced with idle timers.

## 10. State, concurrency and redraws

- **Single writer.** Only the engine writes explanation files. Each write is a read-modify-write inside one synchronous step of the asyncio loop, so follow-ups, refreshes and deletions cannot interleave. A full regeneration rereads the file after Claude returns, so a question asked while Claude was working is kept.
- **Sessions.** One Claude session per project and language. A lock per project queues requests, and the view shows `queued`.
- **Emacs state.** Views are kept in one global registry. Events are matched by request id, and stale events are dropped.
- **Redraws.** `code-reader-ui-render` erases and rebuilds the explanation. It restores:
  - the open or folded state of each section (`expanded` keys);
  - the window's top line and cursor, as anchors of (section id, lines from its heading, column);
  - the cursor's screen position. If the cursor would fall below the window, the top moves up to keep it visible.
- **Why anchors.** A plain text position moves when content above it changes. A section id plus a line offset does not.

## 11. Security model

- Claude runs with `--restricted`, the read-only tools `Read`, `Grep` and `Glob`, `--permission-mode dontAsk`, and no Bash, Edit, Write or web tools. The one folder outside the project that it can read is the folder the project sits in (`_reading_folders`), passed with `--add-dir`, so sibling projects are readable. Not used when that folder is the home folder or the root. Diagram links may point into it. It ignores the user's settings, so hooks do not run. A budget cap applies (default 1.00 USD per call), with effort `low`.
- File paths must lie under the project root after `realpath`.
- Explanation keys are checked as 64 hex digits before they become file names.
- Cache paths are computed by the engine. The client never supplies a path.
- Subprocesses use argument arrays, never a shell.
- Logs record metadata only (request ids, sizes, hashes, phases), not source text.
- The engine has no network port. It listens on a UNIX socket in the state directory.
- Explanation files hold model output and text from the source. They are ordinary files in the user's cache directory.
- Diagram files are Mermaid text that the engine writes from the model's answer. Claude has no write tools. The client runs `mmdc` with an argument array and no shell, and writes the picture only into the render folder.

## 12. Testing

- **Python** (237 tests): unit tests for parsing, validation, the Org round trip, the cache, diagrams and the CLI's argv (including `--add-dir`); the Changed files list, with real git repositories in temporary folders (the main branch, uncommitted edits, a folder inside a repository, the remote's default branch, no main branch); the pipeline for the list (added by `D`, kept by `D` and `g`, worked out again by `s` without a model call, left out with a warning outside git); pipeline tests for the orchestrator (fake CLI), cancellation and supersede, the socket server, and a subprocess engine. Sibling folders: the CLI argv gets `--add-dir` with the project's folder, a link into a sibling project holds while one elsewhere does not, and a project in the home folder reads nothing extra. Pipeline tests for the orchestrator (fake CLI), cancellation and supersede, the socket server, and a subprocess engine. The diagram pipeline tests cover storage, naming, the three-diagram limit, deletion, refresh, regeneration, clearing, and rollback when an answer cannot be stored.
  `python3 -m unittest discover -s tests -t . -p 'test_*.py'`
- **ERT** (163 tests, batch; two are skipped unless evil is on the load path: the evil-snipe test and the `a` test in §8.11; the diagram tests use a fake `mmdc` script and a one-pixel PNG): sync, highlight, detail-line and fold logic; the question box; the key table; saved-explanation lookup; deletion and confirmations; and an end-to-end test through the real engine with the fake CLI. The end-to-end test also checks that Emacs finds the file the engine wrote.
  `emacs -Q --batch -L doom/code-reader -L tests/elisp -l tests/elisp/code-reader-test.el -f ert-run-tests-batch-and-exit`
- **Real CLI** (manual, not in CI): a 77-line file took 23 s and about 1.8 cents. A follow-up question took about 8 s.

**Gaps.** Batch Emacs has no layout, so it cannot check what is on screen. `pos-visible-in-window-p` reads the last redisplay, so the code counts lines with `vertical-motion` instead, and the tests state their premises with the same helper. Not covered: GUI rendering, fringe bars, evil keys other than `a` (§8.11), the author's Doom configuration, several Emacs instances on one state directory, and Org versions other than 9.6.15. Diagrams: no test runs the real `mmdc`, and no test looks at the picture on screen (see §18).

## 13. Risks and limitations

| # | Risk | Impact | Status |
|---|---|---|---|
| 1 | A saved explanation is shown on open without checking the prompts | After a prompt change, the old explanation stays until `g` | Accepted by design, since the cache should last until `g`. A fingerprint check in Emacs is possible (hash the prompt files) |
| 2 | GUI behaviour is unverified | Folds, cursor placement, marks and the panel may differ from the tests | Needs manual review (§14) |
| 3 | Org API dependency | Uses `org-fold-*` and `org-end-of-meta-data`, which exist in Org 9.6+ | Tested on 9.6.15, the version bundled with Emacs 29.4 |
| 4 | Doom's evil-org | Could bind keys in the explanation pane | A hook turns evil-org off in that pane. Other Doom Org modules are untested |
| 5 | Cache grows without limit | Disk use | Only `clear-cache` removes files. No size or age limit |
| 6 | Deleting a question and asking follow-ups start the engine | Slower than a local edit | By design. Both are manual actions, and deletion avoids a race with the engine |
| 7 | Clipboard | Terminal copy only works with `pbcopy` (macOS) | GUI uses the window-system selection |
| 8 | Legacy caches | Old explanations and answers are not carried over | Ignored and cleared by `clear-cache` |
| 9 | Several Emacs instances on one state directory | Unknown | Not tested |
| 10 | Document size | Every answer returns the whole document, so repeated questions make a large response | Acceptable at current sizes. Watch it on long files |
| 11 | Mermaid syntax errors | A diagram that Mermaid cannot draw shows the CLI's message in the pane | The engine checks only the diagram type. `e` opens the source to fix it, and a changed source is drawn again |
| 12 | `mmdc` is an extra install (Node.js 18.19+, Puppeteer, about 500 MB of Chromium) | Diagrams do not render without it | Optional. Text answers do not need it, and the pane names what is missing |
| 13 | A render takes seconds, and the first one starts Chromium | The reader waits for the picture | The render is a process, so Emacs keeps running. Each picture is kept by its source hash |
| 14 | The real `mmdc` has not been run on the author's Mac for this feature | The render path is tested with a fake CLI only | Before relying on it: render one diagram with the real CLI and open it with `v` (§14, items 10 and 11) |
| 15 | A zoomed picture is soft until its sharper render is ready, and each render starts Chromium | The first zoom-in can look blurry for a few seconds | The old picture stays on screen until the new one is ready. Scale is capped by `code-reader-diagram-max-pixels` |
| 16 | The click positions were read from the installed Mermaid 11.17.2 source (class names `actor`, `messageLine0`, `messageText`, the `flowchart-<id>-<n>` ids), not from a rendered SVG | Clicks may miss, or hit the wrong part, if the real output differs | Check §14 item 12 on the Mac, with the real `mmdc`, before relying on clicks |
| 17 | The SVG is parsed with libxml, and HTML labels can hold other constructs than `<br>` and `&nbsp;` | A diagram whose SVG does not parse has no clicks | The message shows the parse error. Only `<br>`, `<hr>`, `<wbr>` and `&nbsp;` are made XML so far |
| 18 | The `[n]` labels are written by Claude, and Mermaid's handling of brackets in participant aliases and message text is not checked here | A label may draw differently, or the whole diagram may fail to render | A failed render shows the mmdc message, and the number keys still work. Check §14 item 14 on the Mac |
| 19 | An arrow with no link of its own is linked to its target class's line, which is not the call | The reader lands on the class, not the call | The link is marked approximate, and the message says so. The prompt asks for the exact call line first |
| 20 | `complete_links` rewrites the Mermaid source (it adds `[n]` to arrows and removes numbers that link nothing) | A rewritten label could draw differently from what Claude wrote | The rewrite is tested on the text only. Check §14 item 16 on the Mac |
| 21 | A change is made by Claude to a diagram that is already drawn, and the engine rewrites the file in place | A bad change replaces a good diagram | The old version is kept as `<name>.previous.mmd`. A change that gives no valid diagram leaves the file alone |
| 22 | The question box in a diagram view shares the key table's window, so the keys are not shown while a change is asked | The reader cannot see the keys while typing | The keys come back when the answer arrives, or when `q` closes the diagram |

## 14. Manual review checklist (GUI)

1. `SPC c r` on a file with a saved explanation: the panes open at once, and the `*code-reader-engine*` buffer does not appear.
2. Move the source cursor line by line across a section boundary. The explanation moves to that section's heading.
3. `TAB` folds and unfolds a section. `S-TAB` folds or unfolds all sections.
4. Ask a question in the box. The question appears under its section, the section opens, and the answer is folded.
5. `d` on a question: the prompt appears, and "yes" removes it from the pane and the file.
6. `g`: "no" changes nothing. "yes" regenerates, and questions on unchanged lines are kept.
7. `M-x code-reader-clear-cache`: "no" deletes nothing.
8. `p`: the path appears in the echo area, and pasting it elsewhere gives the path.
9. Page up and page down in the source move the explanation. Single-line moves do too.
10. `a` on a section, asking for a sequence diagram: the answer ends with a `Diagram:` line, and the `.mmd` file is in the explanation's folder, not in the `.org` file.
11. `v` on that line: the picture appears in the right pane, with the key table under it. `q` returns to the explanation at the same place, `e` opens the `.mmd` source, `+` and `-` zoom, and `h`, `j`, `k` and `l` move a picture that is larger than the pane.
12. Click a participant, a message or a node of a diagram that has links: the left window opens the linked file at the line, and the line is flashed. Try a link into another file of the project, and check that the diagram keeps the focus.
13. Click empty space, or a diagram made before the links existed: a message says why nothing opened.
14. Ask for a sequence diagram of a function: each linked part shows `[n]` in its label on the picture. Type a number and RET, or type a single digit that no longer number starts with: the code opens, and the line is flashed.
15. Press `a` in a diagram and ask for a change, for example "add a retry from Caller to Service". The box says which diagram it changes; the diagram is drawn again with the new path, its new part has a number, and the explanation gets the question under its section. `q` goes back to the explanation, and the file `<name>.previous.mmd` holds the old version.
16. Ask for the submit flow of `UkPayRunAutomatedPaymentsController`: the `CheckoutUrl` return arrow opens the line that calls `SubmitAsync` and shows `[4]`, as `SubmitAsync` does. An arrow the answer gave no line of its own opens the class line and says "approximate".

## 15. Decisions

| Decision | Reason | Alternatives considered |
|---|---|---|
| Org document is both the cache and the display | Folding, readable, and greppable from one text | JSON cache with Emacs rendering (hard to fold or edit); Markdown (no folding) |
| The engine is the only writer of explanation files | Avoids races between follow-ups, refreshes and deletions. Key checks stay in one place | Emacs writes files directly |
| Emacs reads saved explanations | Opening a file must not start Python when the explanation exists | Always ask the engine (rejected) |
| Questions live inside the document | One file to browse. Questions survive `g` by line range | Separate follow-up store (two sources of truth, the previous design) |
| Deletion goes through the engine | Single writer. No Claude call | Emacs edits the file |
| Folders by project and file path | Browsable in Finder and Emacs | Hash-prefix folders (unreadable, which was the original layout) |
| A question about a line is indented text under its item, with the answer in a drawer | A heading folds away everything after it, which hid the items below a question. Plain text is always visible and still sits under its line | A level-3 heading (rejected: folding it hid the later items); a foldable drawer under the item (possible, but needs drawer folding that cannot be checked in batch Emacs) |
| Model in the header, prompts not checked on open | Cheap check without the engine | Fingerprint in Emacs (possible, more code) |
| Diagrams are separate `.mmd` files, linked from the answer | The explanation stays readable, and a diagram is opened only when asked | Diagram text inside the Org file (long, and unreadable in the pane); an online renderer (sends source code to a third party) |
| The engine writes diagram files, and Claude returns only the Mermaid source | Keeps the single-writer rule and Claude's read-only charter | Claude writes the files itself (rejected: it would need write tools) |
| Render with `mmdc` to PNG, into a render folder | Mermaid needs a browser to draw. PNG shows labels reliably in Emacs. Explanation folders stay engine-only | SVG, whose labels are drawn with `foreignObject`, which Emacs's SVG renderer may not show (not tested); a browser tab (leaves Emacs) |
| `v` replaces the explanation in its window, and `q` puts it back | The reader already reads that window. The sync code ignores a window that does not show the explanation, so nothing needs a new guard | A new split or frame (more layout state to restore) |
| Claude decides when a diagram is worth it | Diagrams are for flows and sequences; a sentence is better for most questions | A diagram on every answer (noise, more output, more cost) |
| Code links are `%% jump` comments in the `.mmd` file | One file per diagram, and Mermaid ignores comments, so the diagram draws as before | A sidecar JSON file (two files to keep in step); Mermaid's own `click` links (URLs are sanitized unless `securityLevel` is loose) |
| Click positions come from the SVG beside the PNG | Emacs draws the PNG, which it shows well, and the SVG gives exact boxes and lines | Image pixels alone (no positions); drawing the SVG itself (labels in `foreignObject` may not draw in Emacs) |
| Numbers are written into the element's label by Claude, so Mermaid draws them with the diagram | The numbers line up with their parts at any zoom, and no image compositing is needed. The engine checks that each number is on its element's line | Drawing badges over the picture (Emacs cannot draw over an image); the engine rewriting the Mermaid source (more syntax to get right) |
| Every arrow into code gets a link, and one without its own line is linked to its target class's line, marked approximate | A rule the reader can rely on: every arrow points somewhere, and the approximate ones say so | Leaving unlinked arrows without a target (the reader gets nothing); pointing them at the top of the file (line 1 is usings, not the class) |
| One number per code location, shared by the arrows that land on it | The return arrow `CheckoutUrl` and the call `SubmitAsync` both open line 121, so both show `[4]` | One number per link (the same line would get several numbers) |
| A cross-file jump opens the file in the left window, and the explanation stays for the diagram's file | The explanation and its sync are per file. A second explanation would be a bigger change | A new explanation view for each file the diagram touches |

## 16. Questions for reviewers

1. Is it acceptable that a prompt change takes effect on `g` rather than on open (§13, item 1)?
2. Is it acceptable that deleting a question starts the engine (§13, item 6)?
3. Are the keys `g`, `r`, `a`, `c`, `d`, `p`, `t`, `q`, `TAB` and `S-TAB` free in your Doom setup, and do they fit with evil motion state?
4. Should `r` (section refresh) ask for confirmation too? It currently does not, since it changes one section.
5. Should the summary stay open by default?

## 17. Suggested PR description

The PR currently has an empty description. This document's sections 1, 3 and 16 would make a short one.

## 18. Diagrams in answers

Added after `342138f`, on branch `doom_code_reader_diagrams`. A follow-up question (`a`) can
ask for a diagram: "draw a sequence diagram of checkoutUrl". The answer then links to Mermaid
files that sit beside the explanation.

**Flow.** `a` sends a `follow_up` (or `follow_up_line`) request. The prompt asks Claude for
`diagrams` only when the question wants one, each with a name, a title and Mermaid source
(`FOLLOW_UP_SCHEMA`). The engine (`engine/diagrams.py`):

1. Keeps at most three diagrams, drops any whose source does not start with a known Mermaid
   type, removes a code fence, and cuts the title to one line without square brackets.
2. Writes each diagram to `<name>.mmd` in the explanation's folder, with `-2`, `-3` … if the
   name is taken. This happens before the answer is stored.
3. Appends `Diagram: [[file:NAME.mmd][TITLE]]` lines to the answer, and stores the answer
   under its section as before.
4. If storing the answer fails, removes the diagram files it wrote.

**Lifecycle.** Diagram files are part of the explanation's folder, so they follow it:
`delete_question`, `explain_section` and a full regeneration remove the files that the
document no longer links to (`_edit_section` and `_run_explain`, using `linked_files`).
`clear-cache` removes `*.mmd` with the rest.

**Viewing.** `v` on the line takes the first diagram link there. The client renders the
file to `render/<hash>.png` with `mmdc -i … -o … -s 2 -b white` (the scale and the arguments are a
defcustom). Rendering is a process with a sentinel, so Emacs does not wait. The picture
replaces the explanation in its window. `q` restores the buffer, point and window start. A key table under the picture lists the keys: `+` and `-` zoom, `h`, `j`, `k` and `l` move the view within the picture's edges, `e` opens the source, and `q` quits (the strip is deleted first).

**Sharpness.** Emacs scales a picture up with blur, so a zoomed picture is drawn again at a
higher scale. The scale for zoom `z` is `max(base, ceiling(base × z))`, with base = 2, and it
is cut back so that the picture stays under `code-reader-diagram-max-pixels`. The render runs
in the background, the current picture stays on screen until the new one is ready, and it
replaces the old one only if it is still the same diagram. The size on screen does not change,
so the view keeps its place. Batch Emacs cannot measure a picture (`image-size` needs a window
system), so the tests set the size by hand.

**Why these choices.** See the decision rows in §15. In short: Emacs cannot draw Mermaid, so
the picture comes from `mmdc`; a link keeps the Org document readable and keeps the engine the
only writer; the picture is drawn once per source.

**Clicks.** A click on a part opens its code (§8.9). The engine checks each code link before it is written (§18 flow): the file must be in the project, the element must be in the Mermaid source, and the symbol must be on the line. A link that fails is dropped, and the rest of the diagram keeps its links. Cross-file jumps open the other file in the left window, and the explanation stays for the diagram's own file.

**Status.** The Python tests (237) pass. The ERT tests pass with evil on the load path (162 passing, one skipped for evil-snipe); without evil, 161 pass and two are skipped. The
real `mmdc` has not been run for this feature yet, so the render step is covered only by the
fake CLI. Items 10 and 11 of §14 are the checks on the author's Mac, and the look of the
picture on screen is not tested.
