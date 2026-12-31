# Architecture: Org-mode Code Reader

Design for [PR #2](https://github.com/dangnm/w_d_emacs_dotfiles/pull/2), `doom_code_reader_org_mode` into `main`.
It was first written for the code committed as `342138f`. The diagram work since then is on branch
`code-reader-diagram-split`, [PR #15](https://github.com/dangnm/w_d_emacs_dotfiles/pull/15). It is described in
§8.13 to §8.15, §18 and §19, and drawn in the component diagram in §3.

This is not the user manual (see [README.md](README.md)) or the wire contract (see [PROTOCOL.md](PROTOCOL.md)).
It explains how the parts fit, why they are split this way, and what a reviewer should check.

---

## 1. What the PR does

- Replaces the JSON explanation cache and the Emacs-side section rendering with **one Org-mode document per explanation**. The right pane is an `org-mode` buffer, and the cache file is that same text.
- Questions asked about a section, and section refreshes, are stored **inside that document** as nested headings. The engine writes them. Emacs displays them.
- Opening a file reads a **saved explanation directly from disk**, so the Python engine does not start when an explanation already exists.
- The cache is **browsable**: `cache/<project>-<hash>/<file path>/<scope>-<language>-<key8>.org`.
- New commands: `, p` copies the cache path, `, d` deletes a question through the engine. `, g` and `M-x code-reader-clear-cache` ask for confirmation first.
- Cursor and scroll sync rules are reworked. Fold state, cursor position and the key table are kept across redraws.

Size: 26 files, about 3,600 lines added and about 400 removed. Tests: 123 Python, 82 ERT.

## 2. Goals and non-goals

**Goals**

- Explain a whole file in one Claude call, not per line. The reader scrolls, and the explanation follows.
- Keep explanations readable and foldable.
- A saved explanation lasts until the reader asks to regenerate it (`, g`).
- Claude is read-only. Emacs never writes explanation files; only the engine does.
- Start the engine only when Claude is needed, or when the engine must change a file.

**Non-goals for this PR**

- Migrating the old JSON or hash-folder caches (they are ignored and cleared).
- Checking prompt versions when a saved explanation is opened (see §13).
- Phase 2 features (tree-sitter, LSP).
- Verifying the GUI automatically. The batch tests cannot measure what is on screen (see §12).

## 3. System overview

```mermaid
flowchart LR
  subgraph EMACS["Emacs front end (doom/code-reader)"]
    UI["code-reader-ui.el<br/>explanation pane (Org)"]
    DIA["code-reader-diagram.el<br/>picture, split, keys after the comma"]
    CHAT["code-reader-chat.el<br/>question box"]
    GUIDE["code-reader-guide.el<br/>key table"]
    SESS["code-reader-session.el<br/>requests and events"]
    TR["code-reader-transport.el<br/>NDJSON over UNIX socket"]
  end
  subgraph ENGINE["Python engine (engine/)"]
    SRV["server.py and requests.py"]
    ORC["orchestrator.py<br/>task pipelines"]
    DG["diagrams.py<br/>checks, escapes, code links"]
    CS["changed_store.py<br/>Changed files store"]
    ORG["org.py<br/>document format"]
    CACHE["cache.py<br/>folders, .org and .mmd files"]
    PR["prompts/<br/>templates"]
    CLI["claude/cli.py"]
  end
  FS[("Cache folder<br/>.org and .mmd files")]
  RF[("Render folder<br/>PNG and SVG")]
  CC["Claude Code CLI<br/>read-only tools"]
  MMDC["mmdc<br/>renders Mermaid"]
  GH["gh and git<br/>export only"]

  UI --> SESS
  CHAT --> SESS
  DIA --> CHAT
  DIA --> GUIDE
  DIA --> SESS
  SESS --> TR --> SRV --> ORC
  ORC --> DG
  ORC --> CS
  ORC --> ORG
  ORC --> PR
  ORC --> CLI --> CC
  ORC --> CACHE --> FS
  DIA --> MMDC --> RF
  DIA --> GH
  UI -. "reads a saved explanation" .-> FS
```

The cache folder is the shared state. Emacs reads it without the engine, and writes only the
render folder. The engine is the only writer of explanation files (`.org`) and diagram files
(`.mmd`). Claude is started through the CLI, with read-only tools only.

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
| `server.py` | asyncio UNIX server. NDJSON framing. Routes `explain`, `ping`, `cancel`, `reset_session`, `clear_cache`, `export_cache`, `import_cache`, `status`, `shutdown`. Exits after 30 minutes with no client. |
| `protocol.py` | Message constructors and the list of error codes. |
| `requests.py` | `RequestRegistry`. Active requests by id and view. A newer request for the same view supersedes the older one. |
| `models/request.py` | Validates every `explain` message: task, project root, file under the project (after `realpath`), target range, explanation key (64 hex, since it becomes a file name), size limits. |
| `models/response.py`, `schema.py` | Normalises Claude's structured output. Line numbers are checked against the snapshot, and text is capped. Holds the JSON schemas. |
| `context/collector.py` | Builds the numbered snapshot sent to Claude. `explain_file` sends the whole file (up to 300 000 characters). Other tasks send a window around the target. |
| `prompts/` | `base_system.md` (read-only charter, output language, Org formatting rule) and one template per task, plus `changed_flow.md`: the flow rules of a change, which `changed_question` and `modify_diagram` include for a diagram under the Changed files list. The prompt fingerprint is part of the cache key. The `follow_up`, `follow_up_line` and `modify_diagram` templates ask Claude to search the project for each element that names a file, class, function or service, and to link it (§19). `changed_question` has no such rule. |
| `claude/cli.py` | Finds the `claude` binary, checks required flags, builds argv (read-only tools, `--restricted`, `dontAsk`, budget cap, `--effort low`, session flags). No shell. |
| `claude/stream_parser.py` | Reads `stream-json` output. Counts progress and extracts the result. |
| `claude/session.py` | `SessionStore`: one Claude session per (project root, explanation language), in `sessions.json`. Resumed with `--resume`. |
| `org.py` | The document format. `render()` is the only writer, `parse()` the only reader. Body text is indented, so model text cannot start a heading. `#+KEY_PARTS:` holds the inputs of the key as JSON (§5). |
| `cache.py` | `ExplanationCache`: folder layout, `locate()` by key prefix then full-key check, atomic `put()`, `count()`, `clear()`. Also writes and removes diagram files beside the documents. |
| `archive.py` | Export and import of one project's saved explanations as a zip (§8.17). Export walks the project's folder and keeps only the known kinds of file. Import reads and checks the whole archive, then plans every write before it makes one: it moves documents to the destination folder, rebuilds keys from `#+KEY_PARTS:`, renames diagrams that clash, and merges indexes, version lists and stores. Nothing that exists is overwritten. |
| `diagrams.py` | Mermaid diagrams in answers (§18): checks the source, makes the file name, writes the Org link line, checks the code links against the element names, writes the `%% jump` lines. Writes the ELK renderer line first in a flowchart's file, so that arrow labels do not overlap (the line is left out when the file is read back). Escapes a `;` that ends a statement as `#59;`, keeps named entities such as `#quot;`, and repairs `#name#59;` left by an earlier escape (§19). Claude returns the source; the engine stores it. |
| `project_text.py` | Whether a text is in the project's files: `git grep` in a repository (tracked files), a file-by-file read in any other folder. Checks the text that a diagram says a screen shows (§18) |
| `changed_files.py` | The Changed files list: the main branch's name, and the files the current branch changed since it left it (`git diff --diff-filter=d main...HEAD`, run in the project folder). Git makes it, not Claude. |
| `changed_store.py` | The store of the Changed files list for one commit: its answers and the diagram questions under them. Each explanation of that commit takes its list from it when it is opened, so a change made in one shows in the others the next time they are opened. |
| `siblings.py` | The git repositories in the folder the project sits in, and the store of each one at its current commit, read only. `prompt_block` gives the text for the `siblings` value of the questions about the Changed files list and its diagrams (`changed_question`, `diagram_question`, `modify_diagram`). A sibling without a store at its current commit adds nothing, and a store is never made here. |
| `orchestrator.py` | Pipeline for `explain`, `follow_up`, `explain_section`, `delete_question`, `summarize_questions` (`, S`), `changed_files`, `sync_changed`, `changed_question` and `delete_changed_answer`, and for the diagram tasks `modify_diagram` (`, c`), `diagram_question` (`, a`) and `delete_diagram_question` (`, d`). Carries questions and the changed files over on full regeneration. `_key_parts()` gives the key's inputs, which are stored with each new document. `handle_export_cache` and `handle_import_cache` run the archive (§8.17). Builds result messages. |

### 4.2 Emacs frontend (`doom/code-reader/`)

| Module | Responsibility |
|---|---|
| `code-reader.el` | Customisation group, autoloads, requires. |
| `code-reader-transport.el` | Starts the engine with `make-process`, connects over the UNIX socket with retries, encodes and decodes NDJSON, shuts down. |
| `code-reader-session.el` | `code-reader-view` struct (one per source buffer). Builds requests, dispatches events, applies results, shows saved explanations, handles deletion events. |
| `code-reader-cache.el` | Reads a saved whole-file explanation from disk without the engine. Computes folder and file names the same way the engine does. |
| `code-reader-ui.el` | Two-window layout. Explanation mode, derived from `org-mode`. Keymap, including evil motion state. Renders the document, restores folds and cursor anchors, indexes sections. Makes the `#+KEY_PARTS:` line invisible, since it is for the engine. |
| `code-reader-sync.el` | Scroll and cursor sync rules A to E, with idle-timer debounce and recursion guards (§9). |
| `code-reader-highlight.el` | Fringe bars and range marks. Pure section-lookup functions, unit-testable without buffers. |
| `code-reader-chat.el` | Question box in the bottom panel. Sends `follow_up`. The same box, with the diagram as its subject, shows in a picture's key strip for `, c` and `, a`. Two backspaces in an empty box close it (`code-reader-chat-backspace`). |
| `code-reader-guide.el` | Key table in the bottom panel, and the rules for entering and leaving the explanation pane. The table hides on the next command (`code-reader-guide--post-command`). |
| `code-reader-commands.el` | Interactive commands: open, explain, refresh (confirms), refresh section, delete question (confirms), copy cache path, clear cache (confirms), export and import the project's explanations (§8.17), toggle, close, status, shutdown. |
| `code-reader-diagram.el` | Shows the diagram that an answer links to (`, v`), in the explanation's window or, with `, m`, in a split under the explanation (§8.14, §19). Renders the file with `mmdc` in a process into the render folder, and restores the explanation on `, q` (§18). Reads the `%% jump` links, builds the click map from the SVG render, and opens the linked file on a click (§8.9). In the picture, `, c` and `, a` ask about it (§8.11, §8.12), `, x` copies it for GitHub (§8.15), `, D` marks the changes against the main branch (§8.16), and `, o` and `, i` export and import the project's explanations (§8.17). The same two keys are bound in the explanation pane (`code-reader-explanation-mode-map`, with the evil motion state). `, d` on a question under its node, in the explanation, deletes that question (§8.13). |
| `code-reader-diff.el` | Marks the changes of the file that `, D` picks for the picture (the explanation on screen, else the last jump's file, else the picture's own) against the main branch of its own repository, with overlays (`, D` in the picture, §8.16). Finds the main branch as the engine does, and refuses a file outside git, a buffer with unsaved edits, and a buffer whose file changed on disk. |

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
- The header may hold `#+KEY_PARTS: {...}`, one line of compact JSON with the inputs the key was computed from (task, target, symbol, language, model, project root, file, prompt fingerprint, blob, context version). It is written for explanations made after the export feature. The import rebuilds the key from it for the new project root (§8.17). Emacs hides the line. Explanations without it keep their key on import.
- Questions about a section are `**` headings nested under it. A question about one line is indented text under that line's detail item, with its answer in an `:ANSWER:` drawer that TAB can fold. It is not a heading, so folding it never hides the items after it. Their identity is `:CREATED:`, a microsecond timestamp.
- Section ids are `<snapshot hash, 8 chars>-s<n>`. They are stable for the life of the document.
- Body text is indented by two spaces. Model text therefore cannot create a heading, a drawer or a keyword.
- `* Changed files` sits between `Data flow` and `Notes`. It is absent (`None`) until a whole-file detail (`, D`) or a `changed_files` request works it out, and it is then a list that may be empty. Its `:BASE:` drawer property names the main branch. Each file is an item with its file name, and the full path nested under it. `, g` carries it over, because git makes it and not the model.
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
- **Lifetime:** until `, g`, `clear-cache`, or a manual delete. A prompt change takes effect on `, g`, not on open (see §13).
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
| `summarize_questions` (`, S`) | Yes, in a session of its own | Replaces several questions about one section or line with one question and one answer. The originals are removed, and the diagrams they show are kept under the summary | Yes | `question`, `answer`, `removed`, `document`, `sections` |
| `modify_diagram` (`, c`) | Yes | Rewrites one diagram file, keeping the old one as `<name>.previous.mmd`, and adds a question under the diagram's node | Yes | `answer`, `document`, `sections`, `diagrams` |
| `diagram_question` (`, a`) | Yes | Adds a text question under the diagram's node. The diagram file is not changed | Yes | `document`, `sections` |
| `delete_diagram_question` (`, d`) | **No** | Removes one question under the diagram's node | Yes | `document`, `sections`, `cache_path` |
| `sync_changed` | **No** | Brings a saved whole-file explanation's Changed files list up to date from the store, when it is opened. The file is written only when the list changed | Yes | `document`, `sections`, `cache_path` |

The wire format of each task is in [PROTOCOL.md](PROTOCOL.md).

Other messages: `ping`/`pong`, `cancel`/`cancel_ack`, `reset_session`, `clear_cache`, `export_cache` (`cache_exported`), `import_cache` (`cache_imported`), `status`, `shutdown`/`bye`, `progress`, `cancelled`, `error`.

Error codes: `bad_request`, `claude_not_found`, `claude_timeout`, `claude_failed`, `invalid_response`, `explanation_missing`, `bad_archive`, `internal`.

`explanation_missing` covers a follow-up, refresh or deletion that names an explanation that is no longer cached, or a section or question that no longer exists. Nothing is written in that case.

## 8. Key flows

**8.1 Open a file (`M-x code-reader-open`; `SPC c r r` in §8.18)**
1. `code-reader-open` calls `code-reader-explain-file`, then `commands--explain`.
2. Emacs looks for a saved whole-file explanation (`code-reader-cache-find`).
3. If one is found, `code-reader-session-show-cached` sets the view to `explain_file` with status `cached`, then renders and places it. `code-reader-session-sync-changed` then asks the engine for `sync_changed`, which brings the list up to date from the store. No model is called, but the engine starts.
4. If none is found, the executables are checked, the panes open, and `session-explain` connects. That starts the engine. The engine misses the cache, calls Claude, stores the file, and returns the result.

**8.2 Regenerate (`, g`)**
1. `y-or-n-p` asks first, naming the saved file.
2. `explain` with `use_cache=false`. Claude is asked again.
3. The new document replaces the file. Questions on lines that still match are carried over. Section refreshes are superseded.

**8.3 Ask a question (`, a`, then RET in the box)**
1. `follow_up` for the highlighted section. The Claude session for the project and language is resumed.
2. The engine adds a `**` question under the section and returns the whole document.
3. Emacs re-renders. The section opens, with the new question visible and its answer folded.

**8.4 Refresh one section (`, r`)**
1. `explain_section` for the highlighted section's lines.
2. The section text is replaced and its questions are removed. The rest of the document is unchanged.
3. No confirmation: only one section changes.

**8.5 Delete a question (`, d`)**
1. Point must be on a `**` question heading or in its text, or on a question about a line (its first line or its answer). Otherwise the command refuses without asking.
2. `y-or-n-p` asks first, showing the question text.
3. `delete_question` removes the question in the engine, with no Claude call. The view re-renders with its anchors kept.

**8.5a Summarise questions (`, S`)**
1. `, S` takes the questions the question box would ask about: those about the highlighted line when its detail entry is on screen, otherwise those about the section. It needs two or more. `y-or-n-p` asks first, because the originals are removed.
2. `summarize_questions` makes one model call, in a fresh Claude session that does not join the project's question session. Claude gets the stored questions and answers (without their diagram links), and the section's explanation. It writes one question and one answer, and the engine checks both.
3. The engine replaces the originals with the summary, at the place of the first one. The diagram links of the originals move to the summary's answer, and their questions move under those diagrams. No diagram file is written or removed.

**8.6 Copy the cache path (`, p`)**
The path goes to the kill ring and the clipboard, and the echo area shows it. Clipboard: the window-system selection in a GUI, or `pbcopy` in a terminal on macOS.

**8.7 Clear the cache (`M-x code-reader-clear-cache`)**
`y-or-n-p` asks first. The engine deletes every `.org`, `.mmd` and legacy `.json` file under the cache directory, then the folders left empty.

**8.8 Show a diagram (`, v` on a line with a link)**
1. The answer's line holds `[[file:NAME.mmd][TITLE]]`. `, v` takes the first such link on the line and resolves it in the folder of the saved explanation. A name that is not a diagram name, or a file that is missing, is refused.
2. `mmdc` renders the file into `render/<hash>.png`. The hash covers the source and the render arguments, so a picture that exists is reused without a process. Otherwise the CLI runs as a process with an argument array, and its output goes to a temporary file that is renamed on success.
3. The picture (or the CLI's message) is shown in a `code-reader-diagram-mode` buffer in the explanation's window. The explanation buffer is not touched, and the sync code ignores the window while it shows the diagram. A key table is shown in a strip under the picture, in the style of the explanation's key guide, when the window is tall enough. Zoom is a factor (1.0 fits the picture's width to the pane), kept in the buffer. The pixel size of the drawn picture is kept too, so panning with `h`, `j`, `k` and `l` sets the window's horizontal scroll (in columns) and vertical scroll (in pixels) and stops at the picture's edges.
4. `, q` shows the explanation buffer again, with the point and window start saved in step 3.

**8.9 Click a part of the picture (`mouse-1` on the picture)**
1. `code-reader-diagram-drag-start` (the press) and `code-reader-diagram-click` first call `code-reader-diagram--select-pressed`. It selects the picture's window and runs `code-reader-guide-hide`, so the cursor moves into the picture even when the explanation had it. The picture's mouse keys do not select a window by themselves, which was the cause. The click then reads the offset of the click inside the image (`posn-object-x-y`). The drawn size of the picture is known, so the offset is in the picture's own pixels at any zoom and pan.
2. After the picture is shown, `code-reader-diagram--load-map` reads the `%% jump` lines of the `.mmd` file, and renders the diagram as SVG into the render folder (`<hash>.svg`, once per source). `code-reader-diagram--build-map` parses that SVG with libxml when Emacs has it, and otherwise with `code-reader-diagram--parse-xml`, an Elisp parser that gives the same tree (the Android build has no libxml). With libxml, the HTML labels are first made XML (`&nbsp;`, `<br>`). It collects the rectangles (participants, and the bounds of flowchart node groups after their `translate`), the message lines (`messageLine0`/`messageLine1`), the message labels (`messageText`), and the node groups (`flowchart-<id>-<n>`).
3. A link's shapes are the participant boxes that hold its label, the box of its message (the label and the nearest arrow), or its node box. `code-reader-diagram--link-at` takes the link whose shape is nearest the click, within 6 pixels, in the picture's own pixels.
4. `code-reader-diagram--jump` picks its window with `code-reader-diagram--jump-window`: the window that already shows the linked file (`get-buffer-window`); else the source pane of the explanation beside the picture (`code-reader-ui-source-window`, wherever it is), so that code window changes file; else the window left of the diagram when it shows neither an explanation nor a picture; else a new window left of the diagram. It puts point on the line and pulses it. The file is read with `find-file-noselect`, so it can be any project file. The diagram keeps the focus.
5. A finger on the picture (touch) does not start a mouse drag. touch-screen.el treats a touch on a `down-mouse-1` binding as a mouse drag, and sends one `drag-mouse-1` when the finger lifts, so the picture would move once per touch. `code-reader-diagram-drag-start` is marked `ignored-mouse-command`, so the touch sends `touchscreen-scroll` events for each move instead, and `code-reader-diagram-touch-scroll` pans the picture by them while the finger is down. A touch with no move is still a click (`mouse-1`). A long press runs `code-reader-diagram-touch-hold`, which calls `touch-screen-inhibit-drag`, so the press selects nothing and the moves after it do nothing. The mouse keeps its own binding, which this change does not touch.
6. The app's fast one-finger drag (zoom mode) would pan the whole frame and make `android-auto-focus.el` put the picture back, so it does not take a drag that starts on a picture. `code-reader-diagram--keep-touch-windows` lists the picture windows of the selected frame, and it is on `doom-android-auto-focus-keep-touch-functions`. `android-auto-focus.el` writes their edges in `ipc/focus.json` as `pictures` (see `update-center/CONTRACT.md`), and the app reads them.
7. A held mouse-1 on the picture moves it while the button is held, on macOS, Linux and Windows. Emacs reports a drag only when the button is let go (`drag-mouse-1`), so `code-reader-diagram-drag-start` reads the events itself under `track-mouse`: each `mouse-movement` pans the view by the pointer's move (`code-reader-diagram--follow-pointer`), and the release ends it (`drag-mouse-1` after a move, `mouse-1` without one). A release with no move is a click, as in item 1. Elsewhere, Android included, the press only remembers where it began, and `code-reader-diagram-drag` moves the picture at the release, as before. `code-reader-diagram--follows-pointer-p` chooses between the two.

**8.11 Change a diagram by asking (`, c` in the diagram view)**
1. `code-reader-diagram-change` takes the diagram's strip (the key table's window) and shows the question box there, with the diagram as its subject (`code-reader-chat-ask-diagram`). The box's header says which diagram it changes.
2. RET sends the question as a `modify_diagram` request (`code-reader-chat--send-change`), with the diagram's file name, the explanation key, and a view id of its own. The request's target is the whole file, which the engine does not need.
3. The engine (`_run_modify_diagram`) finds the section whose question links to the diagram (`_section_linking`), and reads the diagram file. It asks Claude with the diagram's source and its links (`_modify_values`, the `modify_diagram.md` prompt), and takes the answer's one diagram. That diagram is checked as any other (`_checked_links`, `complete_links`), and the file is rewritten under its own name, after the old one is kept as `<name>.previous.mmd`.
4. The question and answer are added under the section, and the result carries the diagram. The explanation's document is updated as for a follow-up.
5. The answer is routed back by request id: `code-reader-chat-handle-event` calls the subject's `:after` function, which draws the diagram again (`code-reader-diagram--reopen`), and restores the key table in the strip (`code-reader-diagram--show-keys`).

**8.12 Ask about a diagram (`, a` in the diagram view)**
1. `code-reader-diagram-ask` shows the same question box as `, c`, with the subject's `:kind` set to "question". RET sends a `diagram_question` request (`code-reader-chat--question-request`), with the same fields as the change request.
2. The engine (`_run_diagram_question`) finds where the diagram is shown (`_diagram_owner`): the section question whose answer links it, or the answer under the Changed files list whose diagram it is. It asks Claude with `_modify_values` and the `diagram_question.md` prompt, which asks for text only. The diagram file is never written.
3. For a section question, the answer goes into `Question.diagram_followups`, keyed by the diagram's file name. `org.render` writes it under the diagram's node: `*** Diagram: [[file:NAME][TITLE]]`, with the questions as `****` headings. For an answer under the list, the question is added to that answer in the list's store (`changed_store.save`), and then pulled into this explanation (`changed_store.pull`), so the store keeps it for the other explanations.
4. The result carries the explanation's document, and `code-reader-chat--on-diagram-answer` draws the explanation again from it. The diagram is not drawn again.
5. `org.parse` reads both layouts. A diagram link that sits in an answer's text, from before the node, is read as the answer's link, and the next write moves it into the node.

Under evil, the diagram opens in motion state, where `,` leads to the key menu and `a` is not bound on its own, so evil's text object `a` in visual and operator state is left alone. The ask is reached only through `, a` in motion state. The test `code-reader-test-diagram-a-is-after-the-comma-in-motion-state` runs only with evil on the load path.

**8.10 Open a part from the keyboard (type its number)**
1. Claude writes each linked part's number into its label, as `[n]`. The engine keeps a link only when `[n]` is on the line of its element, and each number is used once (`_numbered_on_line`, `_normalize_links`). The number is written as `"number"` in the `%% jump` line.
2. The links are read from the `.mmd` file when the picture is shown, before the SVG is measured, so the keys work without a click map.
3. Digits 0 to 9 call `code-reader-diagram-type-digit`, which adds the digit to `code-reader-diagram--typed`. A link opens at once when no longer number starts with what is typed. Otherwise the typed digits wait for the next digit or RET. `RET` calls `code-reader-diagram-open-typed`, and `DEL` calls `code-reader-diagram-delete-digit`. The header shows the digits typed.
4. The number opens through the same `code-reader-diagram--jump` as a click.

**8.13 Delete a question under a diagram (`, d` in the explanation)**
1. Point must be on the `****` question under a `*** Diagram:` node, or in its text. `code-reader-session-delete-diagram-question` asks first (`y-or-n-p`), showing the question.
2. `delete_diagram_question` removes it with no Claude call. A question under the Changed files list is removed from that list's store first, and then from the explanation. The diagram file stays, because the node still shows it.

**8.14 Split the diagram with the explanation (`, m` in the picture)**
1. `code-reader-diagram-toggle-split` in a full picture calls `code-reader-diagram--split`. The explanation window is split in half: the explanation goes on top, at its place, and the picture with its key table goes below. The picture keeps the focus.
2. The split is read from the windows on screen. No variable holds it, so a redraw cannot leave it out of step.
3. In the full explanation `, m` does nothing. The other `, m` transitions are in §19.

**8.15 Copy the diagram for GitHub (`, x` in the picture)**
1. `code-reader-diagram-export-github` finds the commit: the one in the diagram's folder when the file is under `commits/<sha>/`, otherwise `HEAD`. It reads the GitHub repository from `origin`.
2. `gh api repos/OWNER/REPO/commits/SHA/pulls` names the pull request, preferring an open one. If the commit is in none, or `gh` fails, the reader is asked for the number.
3. The Mermaid source goes to the kill ring and the clipboard, in a `mermaid` block. A flowchart also gets a `click` line for each element that is a node name and has a code link. The line points at `pull/N/changes#diff-` followed by the SHA-256 of the file's path. Sequence diagrams get no click lines, because Mermaid rejects them there.
4. Only the links stored in the diagram are used. No Claude call is made, and no file changes. The only data sent to GitHub is the owner, the repository and the commit.

**8.17 Export and import the project's explanations (`, o` and `, i` in the picture and in the explanation pane)**
1. `, o` asks for a zip path (default `~/<project>_explanations.zip`; a folder gets that name inside it) and sends `export_cache` with the project root. The engine walks the project's folder in the cache and keeps only the known kinds of file (`archive._kind()`): explanation documents, diagrams, `source.txt`, the Changed files store and index of each commit, and each file's version list. The zip holds `manifest.json` and those files under `cache/`, at their paths relative to the project folder. Nothing is written when there is nothing to keep.
2. `, i` asks for a zip and confirms, then sends `import_cache`. The engine reads and checks the whole archive before it writes anything: the manifest and format version, every name (no absolute names, `..`, backslashes or links), duplicate names, and the size limits. Anything not allowed refuses the whole archive (`bad_archive`). Entries that are not saved-explanation files are counted and ignored.
3. The import plans its writes, then makes them. Each document is parsed and checked against its folder (`#+TITLE:` and `#+BLOB:`) and its file name against its key. A document that passes is placed in the destination folder, which is computed from the destination root (`explanation_folder`).
4. The key. When `#+KEY_PARTS:` is present and its inputs give the stored key, the key is rebuilt with the destination root in place of the old one. The file takes the new key's first eight characters, and `#+KEY:`, `#+KEY_PARTS:` and `#+PROJECT:` are rewritten. Without `#+KEY_PARTS:`, only `#+PROJECT:` is rewritten and the key stays. Whole-file explanations are found either way: Emacs finds them by folder and content, and follow-ups and refreshes send the header key. A block or function explanation is found only by its rebuilt key, so one saved before key inputs were recorded is asked again.
5. Absolute paths in the body text are pointed at the destination root. Explanations quote files by their absolute paths, so each of the old roots (the exported root, and any root a document recorded) is replaced in every body line of the documents, diagrams and stores, as a whole path only (`_rebase`). Header lines are left alone, since they hold the key inputs. The exported root is in the manifest as `source_root`.
6. Diagrams stay beside their documents. A diagram name that the project uses for other text gets a new name, and the document's links to it change to match. Diagrams that no document links to are added where they are missing. A commit's store is written as it is when the project has none. When the project has one, the answers it lacks are added, each with its diagram under a free name. A store without a list takes no answers, because answers are written only under the list. Commit indexes and version lists are merged, with the project's own entries first.
7. A document that already exists under the same name is counted as `present` and left alone, so a second import adds nothing. An import that stops part-way leaves what it wrote, and running it again finishes the job.
8. Why keys are not recomputed for documents without key inputs: the key includes the symbol under the cursor when the question was asked, and the file does not store that symbol. The rebuild therefore uses only the inputs the file stores, and checks them against the stored key first.

**8.16 Mark the changes against the main branch (`, D` in the picture)**
1. `code-reader-diagram-toggle-diff` takes the file from `code-reader-diagram--diff-file`: the view of the explanation on screen, else the file that the last jump from this picture opened (`code-reader-diagram--jumped-file`, set by `code-reader-diagram--jump` for a typed number or a click), else the picture's own view. It finds the file's buffer with `find-buffer-visiting` in any window, and passes it to `code-reader-diff-toggle`. It errors when that file is not open. When the marks go on and no window shows the file, it is shown in the window a jump would use. Turning the marks on refuses a file outside git, a buffer with unsaved edits, and a buffer whose file changed on disk.
2. The file's repository is the top that `git rev-parse --show-toplevel` gives for its folder. The main branch is `code-reader-diff-base` when it is set. Otherwise it is the remote's default branch (`origin/HEAD`), then a local `main` or `master`. The comparison uses `origin/<branch>` when that exists, and the local branch otherwise.
3. `git diff -U0 <merge point> -- <file>` gives the changed hunks of the file on disk. `code-reader-diff-parse` returns the new line numbers that were added, and the removed lines above each new line.
4. Each added line gets an overlay with the `diff-added` face. Each group of removed lines gets an empty overlay whose `before-string` is in `diff-removed`. Each run of unchanged lines between them gets an overlay whose face is the theme's default text colour (`code-reader-diff--mark-unchanged`), so the changed lines keep their syntax colours. Nothing is drawn when the theme gives no real colour, as in batch Emacs. The buffer text does not change, so line numbers and jump links stay the same.
5. A second press removes the overlays. A file that git does not track, or a file with no change, gets a message and no marks.
6. The changes are kept in `code-reader-diff--changes` on the source buffer. `code-reader-ui-mark-changed-sections` colours the `* Lines A–B` headings of the explanation of that file: `code-reader-diff-section-kind` gives `added` when an added line lies in A–B, and `removed` when a removal lies above a line in A–B (a removal belongs to the section whose first line is the line below it). The faces are `code-reader-diff-section-added` (inherits `success`) and `code-reader-diff-section-removed` (inherits `error`). The toggle calls it after each show or hide, and `code-reader-ui-render` calls it after each redraw, which erases the explanation.

**8.18 Show the explanation again (`SPC c r r`) and show the diagram (`SPC c r d`)**
1. `code-reader-commands--current-view` takes the view of the current buffer: a source or explanation buffer has its own, and a picture has the view of the explanation beside it. From a source file with no view, `SPC c r r` makes one and explains the file, while `SPC c r d` says the file has no explanation yet. From any other buffer, both use `code-reader-commands--newest-view`, the newest view whose explanation buffer is live.
2. `SPC c r r` (`code-reader-show-explanation`) calls `code-reader-open` from the source buffer when it is live, which shows the saved explanation and syncs its Changed files list, or explains the file when it has none. Otherwise it shows the view's panes and syncs. The cursor then moves into the explanation. No model is called for a shown explanation.
3. `SPC c r d` (`code-reader-show-diagram`) in a picture draws the same diagram again from its file, in that window, and keeps the return place of `, q`.
4. Elsewhere, when the picture buffer exists and has a diagram, it is drawn again from its file. It goes in the window that shows it, else in the explanation's window, with a fresh return place there. The cursor moves to the picture.
   In both cases the zoom is kept: `code-reader-commands--draw-picture` passes `keep-view` to `code-reader-diagram--show`, which keeps `code-reader-diagram--zoom` for the same source and sharpens the picture again when the zoom needs it. A picture already in its window keeps its pan too. `, v` does not pass `keep-view`, so it still starts at zoom 1.0.
5. Otherwise `code-reader-diagram--first-changed-link` finds the first `[[file:NAME.mmd]]` link under the Changed files heading, searching the explanation buffer. A missing list or a list with no diagram gives a message and changes nothing. The explanation is shown, its point is moved to the link (`org-reveal` opens the answer that holds it), and the diagram is drawn there (`code-reader-diagram--render-into`, the same routine as `, v`).
6. Following the explanation. `code-reader-diagram-follow` draws a view's first Changed files diagram in the first picture window that shows another view's picture. It runs in two places: when `code-reader-commands--show` shows a view (so `SPC c r r`, `code-reader-open` and a picture jump all do it), and when `code-reader-session-loaded-functions` runs for a whole-file explanation that has just been loaded: a saved one in `code-reader-session-show-cached`, or an `explain_file` result in `code-reader-session--on-result`. Question answers do not run them. The picture is drawn with `keep-view` set to `carry` in `code-reader-diagram--show`: the zoom and the scroll place of the picture it replaces are kept, nothing is selected, and the key guide and the cursor stay where they are. `, q` goes back to that explanation. Nothing happens when the explanation is not on screen, when its list has no diagram, or when its diagram file is not saved; the picture then stays as it is.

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

In a split, zoom and pan in the picture also move the explanation's point to the answer of the last question about that picture (`code-reader-diagram--show-last-answer`). The last question is the one with the latest `:CREATED:`, whether it hangs under the diagram's node or under the Changed files list. The focus stays on the picture. In the full picture the explanation does not move.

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

- Claude runs with `--restricted`, the read-only tools `Read`, `Grep` and `Glob`, `--permission-mode dontAsk`, and no Bash, Edit, Write or web tools. The one folder outside the project that it can read is the folder the project sits in (`_reading_folders`), passed with `--add-dir`, so sibling projects are readable. Not used when that folder is the home folder or the root. Diagram links may point into it. The questions about the Changed files list and its diagrams also get the saved Changed files answers of each sibling at its current commit (`siblings.py`), read from the sibling's store and never written. It ignores the user's settings, so hooks do not run. A budget cap applies (default 1.00 USD per call), with effort `low`.
- File paths must lie under the project root after `realpath`.
- Explanation keys are checked as 64 hex digits before they become file names.
- Cache paths are computed by the engine. The client never supplies a path.
- Subprocesses use argument arrays, never a shell.
- Logs record metadata only (request ids, sizes, hashes, phases), not source text.
- The engine has no network port. It listens on a UNIX socket in the state directory.
- Explanation files hold model output and text from the source. They are ordinary files in the user's cache directory.
- Diagram files are Mermaid text that the engine writes from the model's answer. Claude has no write tools. The client runs `mmdc` with an argument array and no shell, and writes the picture only into the render folder.
- The GitHub export (§8.15) runs `gh api` with the user's own `gh` login, and `git` for the commit and `origin`. Each call is a read, and the only data it sends is the owner, the repository and the commit. The diagram text goes to the clipboard and nowhere else.

## 12. Testing

- **Python** (470 tests): `tests/test_archive.py` has 22 for the export and import: the move to a new root with its rebuilt key, the rewrite of absolute paths in the text, the fallback for documents without key inputs, a tampered input list, a second import, diagram renames, store and index merges, unsafe and foreign archives, the two messages, and an end-to-end test in which a block and a whole-file explanation made by the pipeline are cache hits on the other machine with no Claude call. The rest are unit tests for parsing, validation, the Org round trip, the cache, diagrams and the CLI's argv (including `--add-dir`); the Changed files list, with real git repositories in temporary folders (the main branch, uncommitted edits, a folder inside a repository, the remote's default branch, no main branch); the pipeline for the list (added by `, D`, kept by `, D` and `, g`, worked out again by `, s` without a model call, left out with a warning outside git); pipeline tests for the orchestrator (fake CLI), cancellation and supersede, the socket server, and a subprocess engine. Sibling folders: the CLI argv gets `--add-dir` with the project's folder, a link into a sibling project holds while one elsewhere does not, and a project in the home folder reads nothing extra. Pipeline tests for the orchestrator (fake CLI), cancellation and supersede, the socket server, and a subprocess engine. The diagram pipeline tests cover storage, naming, the three-diagram limit, deletion, refresh, regeneration, clearing, and rollback when an answer cannot be stored.
  `python3 -m unittest discover -s tests -t . -p 'test_*.py'`
- **ERT** (321 tests, batch; without evil on the load path eight are skipped, and with it one is skipped; the diagram tests use a fake `mmdc` script and a one-pixel PNG): sync, highlight, detail-line and fold logic; the question box; the key table; saved-explanation lookup; deletion and confirmations; the export and import keys in the picture and the explanation pane; and an end-to-end test through the real engine with the fake CLI. The end-to-end test also checks that Emacs finds the file the engine wrote.
  `emacs -Q --batch -L doom/code-reader -L tests/elisp -l tests/elisp/code-reader-test.el -f ert-run-tests-batch-and-exit`
  With evil, add the evil directories (`-L <straight build>/evil -L <straight build>/evil-collection -L <straight build>/goto-chg`), so the motion-state tests run.
- **Real CLI** (manual, not in CI): a 77-line file took 23 s and about 1.8 cents. A follow-up question took about 8 s.

**Gaps.** Batch Emacs has no layout, so it cannot check what is on screen. `pos-visible-in-window-p` reads the last redisplay, so the code counts lines with `vertical-motion` instead, and the tests state their premises with the same helper. Not covered: GUI rendering, fringe bars, evil keys other than `, a` (§8.11), the author's Doom configuration, several Emacs instances on one state directory, and Org versions other than 9.6.15. Diagrams: no test runs the real `mmdc` from Emacs, and no test looks at the picture on screen (see §18). The GitHub export is tested with a fake `gh`, so no test calls GitHub. The split is tested with real windows in batch Emacs, but its look on a small screen is not tested (§19).

## 13. Risks and limitations

| # | Risk | Impact | Status |
|---|---|---|---|
| 1 | A saved explanation is shown on open without checking the prompts | After a prompt change, the old explanation stays until `, g` | Accepted by design, since the cache should last until `, g`. A fingerprint check in Emacs is possible (hash the prompt files) |
| 2 | GUI behaviour is unverified | Folds, cursor placement, marks and the panel may differ from the tests | Needs manual review (§14) |
| 3 | Org API dependency | Uses `org-fold-*` and `org-end-of-meta-data`, which exist in Org 9.6+ | Tested on 9.6.15, the version bundled with Emacs 29.4 |
| 4 | Doom's evil-org | Could bind keys in the explanation pane | A hook turns evil-org off in that pane. Other Doom Org modules are untested |
| 5 | Cache grows without limit | Disk use | Only `clear-cache` removes files. No size or age limit |
| 6 | Deleting a question and asking follow-ups start the engine | Slower than a local edit | By design. Both are manual actions, and deletion avoids a race with the engine |
| 7 | Clipboard | Terminal copy only works with `pbcopy` (macOS) | GUI uses the window-system selection |
| 8 | Legacy caches | Old explanations and answers are not carried over | Ignored and cleared by `clear-cache` |
| 9 | Several Emacs instances on one state directory | Unknown | Not tested |
| 10 | Document size | Every answer returns the whole document, so repeated questions make a large response | Acceptable at current sizes. Watch it on long files |
| 11 | Mermaid syntax errors | A diagram that Mermaid cannot draw shows the CLI's message in the pane | The engine checks only the diagram type. `, e` opens the source to fix it, and a changed source is drawn again |
| 12 | `mmdc` is an extra install (Node.js 18.19+, Puppeteer, about 500 MB of Chromium) | Diagrams do not render without it | Optional. Text answers do not need it, and the pane names what is missing |
| 13 | A render takes seconds, and the first one starts Chromium | The reader waits for the picture | The render is a process, so Emacs keeps running. Each picture is kept by its source hash |
| 14 | The render path has not been run from Emacs with the real `mmdc` | The render path is tested with a fake CLI only | `mmdc` has been run on this Mac for the escape fix and the export check, but not through `, v`. Before relying on it: render one diagram with the real CLI and open it with `, v` (§14, items 10 and 11) |
| 15 | A zoomed picture is soft until its sharper render is ready, and each render starts Chromium | The first zoom-in can look blurry for a few seconds | The old picture stays on screen until the new one is ready. Scale is capped by `code-reader-diagram-max-pixels` |
| 16 | The click positions were read from the installed Mermaid 11.17.2 source (class names `actor`, `messageLine0`, `messageText`, the `flowchart-<id>-<n>` ids), not from a rendered SVG | Clicks may miss, or hit the wrong part, if the real output differs | Check §14 item 12 on the Mac, with the real `mmdc`, before relying on clicks |
| 17 | The SVG is parsed with libxml, and HTML labels can hold other constructs than `<br>` and `&nbsp;` | A diagram whose SVG does not parse has no clicks | The message shows the parse error. With libxml, only `<br>`, `<hr>`, `<wbr>` and `&nbsp;` are made XML. Without libxml (Android), `code-reader-diagram--parse-xml` reads any void tag and the XML and HTML named entities it knows |
| 18 | The `[n]` labels are written by Claude, and Mermaid's handling of brackets in participant aliases and message text is not checked here | A label may draw differently, or the whole diagram may fail to render | A failed render shows the mmdc message, and the number keys still work. Check §14 item 14 on the Mac |
| 19 | An arrow with no link of its own is linked to its target class's line, which is not the call | The reader lands on the class, not the call | The link is marked approximate, and the message says so. The prompt asks for the exact call line first |
| 20 | `complete_links` rewrites the Mermaid source (it adds `[n]` to arrows and removes numbers that link nothing) | A rewritten label could draw differently from what Claude wrote | The rewrite is tested on the text only. Check §14 item 16 on the Mac |
| 21 | A change is made by Claude to a diagram that is already drawn, and the engine rewrites the file in place | A bad change replaces a good diagram | The old version is kept as `<name>.previous.mmd`. A change that gives no valid diagram leaves the file alone |
| 22 | The question box in a diagram view shares the key table's window, so the keys are not shown while a change is asked | The reader cannot see the keys while typing | The keys come back when the answer arrives, or when `, q` closes the diagram |
| 23 | The Changed-files question prompt (`changed_question.md`) has no link-mapping rule | Diagrams answered from the Changed files list link fewer elements than the others | Open. Its links are also limited to the changed files (`_listed_file_links`), by design. §16, question 6 |
| 24 | The link-mapping rule has not been checked with a live model run | The number of new links, the time and the cost are unknown | Open. Needs one live run on a real file, for example the `control.go` explanation, before and after |
| 25 | The GitHub click links are checked only with `mmdc`, which accepts them | GitHub may draw or route them differently | Open. Paste a copied block into a PR description and check the links (§14, item 22) |
| 26 | The export needs `gh` on Emacs's PATH and a commit that is in a pull request | Without them, the reader is asked for the number, and nothing is looked up | By design. `code-reader-diagram-gh-program` sets the program |
| 27 | The `#name;` rule: a literal `#word;` in a label is read as a named entity | An unknown name draws as `&word;` | Accepted. The prompts ask for a comma or "and" in place of a semicolon |
| 28 | The split halves the pane's height | On a small screen, the picture and its key table may be too short. The key table is dropped when it does not fit | Not checked on a small screen. §14, item 17 |
| 29 | `, D` finds the main branch by git: origin/HEAD, then a local main or master | A clone without origin/HEAD compares with the wrong branch, such as main where the team uses staging | Set `code-reader-diff-base`. The Changed files list uses the same rule (§15) |
| 30 | The marks are made when `, D` is pressed, and then follow the file on disk | After a later save or edit, the marks are stale until `, D` is pressed twice. The buffer text is never changed | Press `, D` twice to refresh. Unsaved edits are refused |
| 31 | The colours and the removed-line placement were tested in batch Emacs only | The look in a window, with the colours of the theme, is not checked | Check §14, item 24 |
| 32 | A carried link keeps the line it had before the change | If the code has moved, the link may point at the wrong line | Limited: a carried link goes through the same project check, so a link whose symbol is no longer on its line is dropped, and the box is asked for again |
| 33 | A quoted text found in the project can belong to another screen (`Automated payment` also appears in `ApprovedStateView.tsx`) | The check confirms that the text exists, not that it is the button the arrow means | Limited: the arrow's file link shows the code. Check the labels on a real change |
| 34 | `no button` and `page load` are accepted for any arrow out of a screen | The model can use them to skip naming a real control | Open: check the labels on a live run, and tighten the rule if they are used for controls |
| 35 | The screen labels have not run against the live model, or in Emacs. `mmdc` renders the escaped `#quot;` labels, but the picture on a Mac is not checked | The number of retries, the cost, and the look of the labels are unknown | Open: restart the engine, then press `, c` on the payment diagram |

## 14. Manual review checklist (GUI)

1. `SPC c r r` on a file with a saved explanation: the panes open at once, and the `*code-reader-engine*` buffer does not appear.
2. Move the source cursor line by line across a section boundary. The explanation moves to that section's heading.
3. `TAB` folds and unfolds a section. `S-TAB` folds or unfolds all sections.
4. Ask a question in the box. The question appears under its section, the section opens, and the answer is folded.
5. `, d` on a question: the prompt appears, and "yes" removes it from the pane and the file.
6. `, g`: "no" changes nothing. "yes" regenerates, and questions on unchanged lines are kept.
7. `M-x code-reader-clear-cache`: "no" deletes nothing.
8. `, p`: the path appears in the echo area, and pasting it elsewhere gives the path.
9. Page up and page down in the source move the explanation. Single-line moves do too.
10. `, a` on a section, asking for a sequence diagram: the answer ends with a `Diagram:` line, and the `.mmd` file is in the explanation's folder, not in the `.org` file.
11. `, v` on that line: the picture appears in the right pane, with the key table under it. `, q` returns to the explanation at the same place, `, e` opens the `.mmd` source, `+` and `-` zoom, and `h`, `j`, `k` and `l` move a picture that is larger than the pane.
12. Click a participant, a message or a node of a diagram that has links: the window that shows the linked file, or else the source pane beside the explanation, opens it at the line, and the line is flashed. Try it with the code on the right of the picture and the explanation above the picture: the code on the right should change file, and no new window should appear. Try a link into another file of the project, and check that the diagram keeps the focus.
13. Click empty space, or a diagram made before the links existed: a message says why nothing opened.
14. Ask for a sequence diagram of a function: each linked part shows `[n]` in its label on the picture. Type a number and RET, or type a single digit that no longer number starts with: the code opens, and the line is flashed.
15. Press `, a` in a diagram and ask for a change, for example "add a retry from Caller to Service". The box says which diagram it changes; the diagram is drawn again with the new path, its new part has a number, and the explanation gets the question under its section. `, q` goes back to the explanation, and the file `<name>.previous.mmd` holds the old version.
16. Ask for the submit flow of `UkPayRunAutomatedPaymentsController`: the `CheckoutUrl` return arrow opens the line that calls `SubmitAsync` and shows `[4]`, as `SubmitAsync` does. An arrow the answer gave no line of its own opens the class line and says "approximate".
17. `, m` in a picture: the explanation goes above, at its place, and the picture with its key table goes below. `, m` in the picture half shows the picture alone, and `, m` in the explanation half shows the explanation alone and closes the picture. `, q` in the picture half closes the picture. On a small or tablet screen, check that the half-height pane is still usable and that nothing overlaps.
18. In the split, `, v` on another diagram link draws it below, and the explanation stays above. The key guide shows only in the bottom pane, and it hides on the next key typed in either pane.
19. In the split, zoom with `+` or `-`, or pan with `h`, `j`, `k` or `l`: the explanation moves to the answer of the last question about that picture, and the focus stays on the picture.
20. `, a` in a picture asks a text question. The answer appears under the diagram's `*** Diagram:` node in the explanation, and the diagram file does not change. `, d` on that question, in the explanation, asks first, removes the question, and leaves the `.mmd` file.
21. `, c` on a diagram listed under Changed files: the picture is drawn again, the old file is kept in the store as `<name>.previous.mmd`, and the question appears under the diagram's node.
22. `, x` on a flowchart: paste the clipboard into a PR description on GitHub. The click links should open the file diffs of that pull request, and the diagram should draw as it does in Emacs.
23. In an empty question box, press backspace twice. The first shows "Beginning of buffer", and the second closes the box.
24. `, D` in the picture: the file that the explanation beside the picture is about shows the changes against the main branch, whichever window its buffer is in. Try a file that a diagram link opened, too; the explanation then shows that file, so `, D` marks it. Added lines have the diff background, and removed lines appear in red above where they were. Unchanged lines should be in the normal text colour, and the changed lines should keep their syntax colours. For a repository whose main branch is `staging`, the comparison is with `staging`. Press `, D` again to remove the marks. On a file with unsaved edits, `, D` asks you to save first.

## 15. Decisions

| Decision | Reason | Alternatives considered |
|---|---|---|
| Org document is both the cache and the display | Folding, readable, and greppable from one text | JSON cache with Emacs rendering (hard to fold or edit); Markdown (no folding) |
| The engine is the only writer of explanation files | Avoids races between follow-ups, refreshes and deletions. Key checks stay in one place | Emacs writes files directly |
| Emacs reads saved explanations | Opening a file must not start Python when the explanation exists | Always ask the engine (rejected) |
| Questions live inside the document | One file to browse. Questions survive `, g` by line range | Separate follow-up store (two sources of truth, the previous design) |
| Deletion goes through the engine | Single writer. No Claude call | Emacs edits the file |
| Folders by project and file path | Browsable in Finder and Emacs | Hash-prefix folders (unreadable, which was the original layout) |
| A question about a line is indented text under its item, with the answer in a drawer | A heading folds away everything after it, which hid the items below a question. Plain text is always visible and still sits under its line | A level-3 heading (rejected: folding it hid the later items); a foldable drawer under the item (possible, but needs drawer folding that cannot be checked in batch Emacs) |
| Model in the header, prompts not checked on open | Cheap check without the engine | Fingerprint in Emacs (possible, more code) |
| Diagrams are separate `.mmd` files, linked from the answer | The explanation stays readable, and a diagram is opened only when asked | Diagram text inside the Org file (long, and unreadable in the pane); an online renderer (sends source code to a third party) |
| The engine writes diagram files, and Claude returns only the Mermaid source | Keeps the single-writer rule and Claude's read-only charter | Claude writes the files itself (rejected: it would need write tools) |
| Render with `mmdc` to PNG, into a render folder | Mermaid needs a browser to draw. PNG shows labels reliably in Emacs. Explanation folders stay engine-only | SVG, whose labels are drawn with `foreignObject`, which Emacs's SVG renderer may not show (not tested); a browser tab (leaves Emacs) |
| `, v` replaces the explanation in its window, and `, q` puts it back | The reader already reads that window. The sync code ignores a window that does not show the explanation, so nothing needs a new guard | A new split or frame (more layout state to restore) |
| Claude decides when a diagram is worth it | Diagrams are for flows and sequences; a sentence is better for most questions | A diagram on every answer (noise, more output, more cost) |
| Code links are `%% jump` comments in the `.mmd` file | One file per diagram, and Mermaid ignores comments, so the diagram draws as before | A sidecar JSON file (two files to keep in step); Mermaid's own `click` links (URLs are sanitized unless `securityLevel` is loose) |
| Click positions come from the SVG beside the PNG | Emacs draws the PNG, which it shows well, and the SVG gives exact boxes and lines | Image pixels alone (no positions); drawing the SVG itself (labels in `foreignObject` may not draw in Emacs) |
| Numbers are written into the element's label by Claude, so Mermaid draws them with the diagram | The numbers line up with their parts at any zoom, and no image compositing is needed. The engine checks that each number is on its element's line | Drawing badges over the picture (Emacs cannot draw over an image); the engine rewriting the Mermaid source (more syntax to get right) |
| Every arrow into code gets a link, and one without its own line is linked to its target class's line, marked approximate | A rule the reader can rely on: every arrow points somewhere, and the approximate ones say so | Leaving unlinked arrows without a target (the reader gets nothing); pointing them at the top of the file (line 1 is usings, not the class) |
| One number per code location, shared by the arrows that land on it | The return arrow `CheckoutUrl` and the call `SubmitAsync` both open line 121, so both show `[4]` | One number per link (the same line would get several numbers) |
| A cross-file jump shows the file in the window that already shows it, or else in the source pane beside the explanation, and the explanation pane switches to that file's explanation | The explanation and its sync are per file. A second explanation would be a bigger change | A new explanation view for each file the diagram touches |
| `, m` splits the picture's window with the explanation, and the split is read from the windows on screen | Nothing stores the layout, so a redraw or a closed window cannot leave a stale state behind | A stored layout state (one more thing to restore after each redraw) |
| Diagram questions sit under a `*** Diagram:` node, and each question is a `****` heading | The questions fold with their picture, and the heading says which picture a question is about | Indented text under the link line (it has no heading to fold with, and the questions would not sit under the picture) |
| `, a` answers in text only (`diagram_question`), and `, c` rewrites the file (`modify_diagram`) | A question must not change the picture. Two tasks with two prompts keep each rule simple | One task with a mode flag (the prompt would have to switch its rules) |
| A `;` is escaped as `#59;`, but `#name;` entities and colours such as `#fff;` are kept | Mermaid reads `#quot;` as a quote and `#fff;` as a colour. Escaping every `;` broke both | Escape every `;` (the earlier rule, which broke `#quot;` and colours) |
| Changed-files diagram questions are stored in the list's store, shared by the explanations of one commit | A question about a changed file should show in each explanation of that commit | Keep the question only in the explanation that asked it (the others would not show it) |
| The first diagram of a change is always its flow: callers on the left, changed files in the middle, external services on the right, steps numbered in run order. The engine checks it and asks once more when it breaks the rules | A reader sees who calls the change, what it calls and in what order, for every question under the list | Leave the shape to the model's judgement (callers and order then go missing on some answers), or have the engine draw the diagram from a structured answer (more code) |
| A change keeps each unchanged box's link from the previous diagram, and asks once more for a file box that has no link | On a real diagram, a change had kept 2 of 10 links. Carried links need no model call, and a missing link gets one retry | Ask the model to search for every link again on each change (it searched little and dropped labels, which caused the loss), or keep the whole previous diagram (new boxes get no links) |
| An arrow out of a screen quotes its button, dialog or page, and the engine checks each quoted text against the project | The reader sees what the screen shows, such as `(button "Automated payment", dialog "Process payments")`, and an invented text is caught | Prompt only (the model can skip it or invent the text), or have the engine draw the labels from a structured answer (more code) |
| The GitHub export copies only the stored links, with no Claude call | It is quick and repeatable, and it copies links the reader has already checked | Ask Claude at export time (a cost each time, and the links can change between runs) |
| Links to files come from the prompt, and the validator is unchanged | The existing check (the symbol is on the named line) still holds. A file-only link needs a validator change and new tests, so it stays limited to the Changed files list | Allow file-only links everywhere now (not done for this change) |
| The pull request is found from the commit with `gh api` | The commit is already known from the diagram's folder or `HEAD`, and the pull request is one lookup | Ask for the number every time (more typing) |
| `, D` marks the source buffer with overlays, rather than showing a generated diff | The buffer stays the file, so line numbers, jump links and the explanation sync keep working. Turning the marks off removes the overlays | Replace the left buffer with a unified diff, as on GitHub. The sync and jump code would then need a second buffer, and the file would not be shown while the diff is |
| The changes compare the file on disk with the merge point of the main branch and HEAD | The marks need the line numbers of the file on screen, so uncommitted edits must count, and the colours then match what is shown | Committed changes only, as in the pull request. The colours would be off for any uncommitted edit |
| The main branch is found by the engine's rule, and the remote-tracking branch is compared | Both places agree on the branch, and a stale local branch is not used | Ask for the branch each time (more typing) |

## 16. Questions for reviewers

1. Is it acceptable that a prompt change takes effect on `, g` rather than on open (§13, item 1)?
2. Is it acceptable that deleting a question starts the engine (§13, item 6)?
3. Is the comma free in your Doom setup? In the explanation pane and the picture it replaces evil's reverse find-char (`,` in motion state), and the letters after it are the keys of §8.
4. Should `, r` (section refresh) ask for confirmation too? It currently does not, since it changes one section.
5. Should the summary stay open by default?
6. Should the Changed-files question prompt (`changed_question.md`) get the same link-mapping rule as the other prompts, as a separate change (§13, item 23)?
7. Is a half-height split usable on a small screen, or should the key table be left out of the split by default (§13, item 28)?

## 17. Suggested PR description

The PR currently has an empty description. This document's sections 1, 3 and 16 would make a short one.

## 18. Diagrams in answers

Added after `342138f`, on branch `doom_code_reader_diagrams`. A follow-up question (`, a`) can
ask for a diagram: "draw a sequence diagram of checkoutUrl". The answer then links to Mermaid
files that sit beside the explanation.

**Flow.** `, a` sends a `follow_up` (or `follow_up_line`) request. The prompt asks Claude for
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

**Viewing.** `, v` on the line takes the first diagram link there. The client renders the
file to `render/<hash>.png` with `mmdc -i … -o … -s 2 -b white` (the scale and the arguments are a
defcustom). Rendering is a process with a sentinel, so Emacs does not wait. The picture
replaces the explanation in its window. `, q` restores the buffer, point and window start. A key table under the picture lists the keys: `+` and `-` zoom, `h`, `j`, `k` and `l` move the view within the picture's edges, `, e` opens the source, and `, q` quits (the strip is deleted first).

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

**Clicks.** A click on a part opens its code (§8.9). The engine checks each code link before it is written (§18 flow): the file must be in the project, the element must be in the Mermaid source, and the symbol must be on the line. A link that fails is dropped, and the rest of the diagram keeps its links. Cross-file jumps show the other file in the window that already shows it, or else in the source pane beside the explanation (§8.9, `code-reader-diagram--jump-window`), and the explanation pane above the picture switches to that file's explanation (`code-reader-diagram--show-explanation-of`).

**Status.** The Python tests (401) pass. The ERT tests (255) pass: with evil on the load path one
is skipped, and without it six are (§12). The real `mmdc` has been run on this Mac for the
escape fix and the export check, but the render step inside Emacs is still covered only by the
fake CLI. Items 10 and 11 of §14 are the checks for `, v`, and the look of the picture on screen
is not tested.

## 19. Diagram view: layout, questions, changes and export

The diagram view (§8.8 to §8.15) has three layouts. The picture can be shown alone, or split
with the explanation, or the explanation can be shown alone. The diagram below shows how `, v`,
`, m` and `, q` move between them. A split is the picture's window with the explanation above it.

```mermaid
stateDiagram-v2
  [*] --> Explanation
  Explanation --> Picture: v on a diagram link
  Picture --> Split: m
  Split --> Split: v on another diagram link
  Split --> Picture: m in the picture half
  Split --> Explanation: m in the explanation half
  Split --> Explanation: q in the picture half
  Picture --> Explanation: q
```

- In the full explanation, `, m` does nothing, because no picture is on screen.
- The key guide of the explanation and the picture's own key table are cleared by the next key typed in Code Reader (`code-reader-guide--post-command`, `code-reader-diagram--pre-command`). In a split the guide shows only in the bottom pane.
- In a split, zoom and pan move the explanation to the last answer about the picture (§9).

Asking (`, a`) and changing (`, c`) use the same question box, shown in the picture's key strip. They
are separate tasks, so a question never changes the picture. Deleting (`, d`) is in the explanation.

```mermaid
sequenceDiagram
  actor R as Reader
  participant P as Picture and question box
  participant E as Explanation
  participant T as Engine
  participant C as Claude CLI
  participant F as Cache folder

  R->>P: c or a on the picture
  P->>P: question box in the key strip
  R->>P: type the question and RET
  P->>T: modify_diagram (c) or diagram_question (a)
  T->>F: read the diagram file and the explanation
  T->>C: question, diagram source and code links (read-only)
  C-->>T: text answer, and a diagram for c
  opt c, when the answer gives one valid diagram
    T->>F: keep the old file as name.previous.mmd and write the new one
  end
  T->>F: nest the question under the diagram's node
  T-->>P: result with the document
  P->>P: draw the picture again and restore the keys
  R->>E: d on a question under the node
  E->>T: delete_diagram_question, no Claude call
  T->>F: remove the question and keep the diagram file
```

**Escaping labels.** Mermaid ends a statement at a bare `;`, so the engine (`escape_statement_ends`
in `diagrams.py`) writes such a `;` as `#59;`. A named entity such as `#quot;`, and a colour such
as `#fff;`, keep their `;`. A stored `#name#59;`, from an earlier escape, is repaired to `#name;`.
The Emacs loader (`code-reader-diagram--mermaid-text`) applies the same rule when it draws, so
a file on disk does not change. One cost: a literal `#word;` in a label is read as an entity, so
an unknown name draws as `&word;`.

**Quoting labels.** Mermaid takes a bracket, parenthesis, brace or `@` in an arrow label between
pipes that is not quoted as the start of a box or an animation, so `A -->|14. [13] Submit| B` fails
to parse. The engine writes such a label in quotes (`quote_arrow_labels`, as `|"14. [13] Submit"|`),
and a straight quote inside it as `#quot;`. The Emacs loader (`code-reader-diagram--quote-label`)
does the same when it draws, so a saved file that the engine wrote before this is repaired on
screen. Labels in the `-- text -->` form were not affected in the characters tested with `mmdc`.

**Mapping elements to project files.** The `follow_up`, `follow_up_line` and `modify_diagram`
prompts ask Claude to search the project with Glob and Grep for each element that names a file,
class, function, module, configuration block or service, and to Read the file to confirm the
line. A whole-file element gets the line of the file's main definition and an identifier written
on that line, and it is labelled with the file name, such as `A["[3] rules.go"]`. An element the
project does not define gets no link. Each place a link opens has one number, and elements that
open the same file and line share it.

The validator is unchanged. `_link_holds` still requires the symbol to be on the line it names,
and only the Changed-files flow (`file_links=True`) accepts a file-only link. The
`changed_question` prompt has no such rule (§13, item 23).

**Keeping links in a change.** A change to a diagram under the Changed files list is checked after
the model answers (`_ask_flow`, `_run_modify_diagram`). A box whose label is unchanged and that gets
no new link keeps its previous link and number (`carry_links`). A linked box whose number is missing
from its label gets the number back when it is free (`number_unlabelled_links`). Then every link goes
through the project check. A file box with no link, or a link the project does not confirm, is reported
in a second request (`_link_problems`). The second answer stands. Any gap still there is noted in the
answer (`_gaps_note`), and the diagram is kept.

**Screen labels.** An arrow into or out of a screen (a box that names a `.tsx`, `.jsx`, `.html`, `.vue` or `.svelte` file, or is linked to one) must quote the button, dialog or page it shows, or say `page load` or `no button` (`ui_label_problem`). Each quoted text must be in the project (`project_text.contains`). The engine writes the straight quotes inside a flowchart label as `#quot;` (`escape_arrow_quotes`), since Mermaid ends a label at a quote. A missing quote or an unknown text takes the same single retry as a missing link, and a second answer that still has one is kept with the note. Sequence messages are not escaped, and their quotes render as they are (checked with `mmdc`).

**Export.** `, x` copies the stored diagram to the clipboard, with pull-request links for its
flowchart elements (§8.15). It uses only the links the model already gave. It does not ask the
model for more.
