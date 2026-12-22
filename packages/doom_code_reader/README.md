# Doom Code Reader

An AI-assisted code reader for Doom Emacs. The source stays on the left and
explanations appear on the right, organised into sections that line up with the
code. Scrolling either pane moves the other. The explanations come from the
Claude Code CLI, which runs in read-only mode and never edits your files.

Status: **Phase 1 (MVP)**. See [Roadmap](#roadmap).

## How it fits together

```
 Doom Emacs (doom/code-reader/*.el)            Python engine (engine/)
 ┌──────────────────────────────┐   UNIX     ┌──────────────────────────────┐
 │ two-pane UI, scroll sync,    │◄──socket──►│ request validation, cache,   │
 │ highlights, click-to-jump    │  NDJSON    │ context window, prompts,     │
 └──────────────────────────────┘            │ session store, claude runner │
                                             └──────────────┬───────────────┘
                                                            │ claude -p
                                                            │ --output-format stream-json
                                                            ▼
                                                     Claude Code CLI (read-only)
```

- The engine is a standard-library-only Python daemon. Emacs starts it on demand
  and it exits after 30 minutes without clients.
- Emacs talks to it over a UNIX socket with one JSON object per line. The
  contract is in [PROTOCOL.md](PROTOCOL.md).
- Each project gets its own Claude session, so follow-up explanations reuse
  context. Sessions are resumed with `--resume`.
- Each explanation is an Org document, cached on disk under a key made from task,
  target, language, model, prompt version, and the content of the file (its git blob
  id). The cache file is the document the right pane shows. The content is the version
  of the file, so the same content on any branch or commit has the same explanation.
  An edit is a new version: when it has no explanation yet, the unchanged sections of the
  nearest earlier version are carried over, and only the changed sections are explained
  again. `, g` explains the whole file again. A change to a prompt applies when you next
  press `, g`. See [Where explanations are stored](#where-explanations-are-stored).

## Requirements

- macOS or Linux, GNU Emacs 29+ (developed on 29.4), Doom Emacs.
- Python 3.10+. Neither backend uses third-party packages: the model API
  backend calls the providers over HTTPS with the standard library, see [Model APIs and Android](#model-apis-and-android).
- Either the Claude Code CLI (developed on 2.1.330), with a Claude login
  (`claude` run once interactively) or an API key. The engine checks the flags
  it needs at startup and reports any that are missing. Or a model API key, for
  example on Android, where the CLI does not run.
- For diagrams only (optional): Node.js 18.19 or newer and the Mermaid CLI, `mmdc`.
  See [Diagrams](#diagrams).

## Setup

The dotfiles' `doom_3_0_0_pre_config.org` already loads the package and binds
the keys (section "Code reader config"). After pulling the change, run
`SPC h r r` or `doom sync`, then restart Emacs.

To load the package without Doom, add it to `load-path` and call
`code-reader-open`.

### Settings

All settings live in the `code-reader` customize group (`M-x customize-group`):

| Variable | Default | Purpose |
|---|---|---|
| `code-reader-python-command` | `"python3"` | interpreter for the engine |
| `code-reader-claude-command` | auto | path to `claude` (`~/.local/bin/claude`, then `PATH`) |
| `code-reader-explain-language` | `"English"` | language of explanations (change it with `M-x code-reader-set-language`) |
| `code-reader-timeout` | `300` | seconds before a request is abandoned (whole-file explanations can take minutes) |
| `code-reader-model` | `nil` | model for requests: `claude-opus-4-6` for the CLI, or a name with a provider in front for a model API (see [Model APIs and Android](#model-apis-and-android)). `nil` uses `DOOM_CODE_READER_MODEL`, else the CLI default |
| `code-reader-effort` | `"low"` | reasoning effort (`low`, `medium`, `high`, `xhigh`, `max`). Low is several times faster and cheaper. Run `code-reader-shutdown-engine` after changing it |
| `code-reader-claude-env-remove` | `("ANTHROPIC_API_KEY")` | variables removed before calling `claude` |
| `code-reader-state-directory` | `~/.cache/doom-code-reader/` | cache, sessions, logs, rendered diagrams (see [Where explanations are stored](#where-explanations-are-stored)) |
| `code-reader-mermaid-command` | `"mmdc"` | the Mermaid CLI that draws diagrams: a name on `exec-path`, or a full path |
| `code-reader-mermaid-args` | `("-b" "white")` | extra arguments for the Mermaid CLI: a white background |
| `code-reader-diagram-scale` | `2` | scale of a diagram picture at zoom 100% (the Mermaid CLI's `-s`). Zoomed pictures are drawn again at a higher scale |
| `code-reader-diagram-max-pixels` | `16000000` | most pixels a zoomed diagram picture may have, so that a large diagram does not use too much memory |

`code-reader-claude-env-remove` defaults to dropping `ANTHROPIC_API_KEY`. The
CLI then uses your claude.ai login. An exhausted or invalid key in the shell
would otherwise make every request fail with "Credit balance is too low".
Set the list to `nil` to use the key instead. The model API backend does not
use this list.

## Model APIs and Android

The Claude Code CLI does not run on Android. The engine can answer with a model
API key instead, from Anthropic, OpenAI, Google Gemini, or a LiteLLM proxy. The
model name chooses the provider and the key:

| Model name | Goes to | Key variable |
|---|---|---|
| `claude-opus-4-6` (no provider) | Claude Code CLI | your Claude login |
| `anthropic/claude-opus-4-6` | Anthropic API | `DOOM_CODE_READER_MODEL_KEY` |
| `openai/gpt-6.1-sol` | OpenAI API | `DOOM_CODE_READER_MODEL_KEY` |
| `gemini/gemini-3.1-flash-lite` | Google Gemini API | `DOOM_CODE_READER_MODEL_KEY` |
| `litellm/openai/gpt-6.1-sol` | LiteLLM proxy | `LITELLM_API_KEY` at `LITELLM_BASE_URL` |
| `litellm/gemini/gemini-3.1-flash-lite` | LiteLLM proxy, which calls Gemini | `LITELLM_API_KEY` at `LITELLM_BASE_URL` |

Gemini works both ways. `gemini/…` calls Google directly, with
`DOOM_CODE_READER_MODEL_KEY`. `litellm/gemini/…` calls it through the proxy,
like any other model. The proxy name is the one the company scripts use, such as
`gemini/gemini-2.5-flash`, so `litellm/gemini/gemini-3.1-flash-lite` sends
`gemini/gemini-3.1-flash-lite` to the proxy.

For step-by-step setup on each platform, and how to check it, see [ENVIRONMENT.md](ENVIRONMENT.md).

Set these environment variables before Emacs starts. The engine reads them when
it starts, so after a change run `code-reader-shutdown-engine`, or restart Emacs.

| Variable | Purpose |
|---|---|
| `DOOM_CODE_READER_MODEL` | model name, used when `code-reader-model` is `nil` |
| `DOOM_CODE_READER_MODEL_KEY` | API key of the provider named in the model name |
| `LITELLM_API_KEY` | key of the LiteLLM proxy (the key the company scripts use) |
| `LITELLM_BASE_URL` | address of the LiteLLM proxy (the address the company scripts use before `/models`) |
| `DOOM_CODE_READER_FOLDERS` | extra folders the reader may read, separated by `:` |

Keys are read only from these variables. A provider key is never sent to a
LiteLLM proxy, and the LiteLLM key is never sent to a provider. Keys are not read
from project files, and the engine never prints them.

The model API backend needs no packages: it calls each provider's HTTPS API with
the Python standard library. Nothing is installed with `pip`.

On Android, the app ships Python and its library (`libpython.so` and
`python-stdlib.zip`), so no Termux is needed. Put the settings in `~/.env` inside
Emacs (the file is `files/.env` in the app's data folder, and Emacs's HOME is
that folder). Only `DOOM_CODE_READER_*` and `LITELLM_*` names are read, in the
form `NAME=value`, one per line:

```sh
DOOM_CODE_READER_MODEL=anthropic/claude-opus-4-6
# Your key. Comments go on their own line: the text after the = is the value.
DOOM_CODE_READER_MODEL_KEY=...
```

The app writes `~/.env.example` with every setting commented out, as a template.
Copy it to `~/.env` and fill in the values. The app never writes `~/.env` itself.

The app reads the file when it starts, so restart the app after a change. This
path is not yet tested on a device.

What a model API answer can do, and what it cannot:

- The reader can read and search the project, the folder beside it, and the
  folders in `DOOM_CODE_READER_FOLDERS`, with the same three read-only tools
  as the CLI (Read, Grep, Glob). A symbolic link is followed only if its target
  is inside those folders.
- A question carries the saved explanation, with the questions already asked,
  because the API has no session to remember them.
- Each question has limits: 40 model steps, 120 tool calls, and 1.5 million
  tokens in all. Past a limit the question stops with a message, and it does
  not return a partial answer. The limits are in `engine/api/types.py`.
- Each model call gets 120 seconds, with one retry, so a stuck call fails in a few
  minutes with a message instead of hanging. The whole question keeps its own, longer limit.
- Searches use ripgrep (`rg`) when it is installed, which is much faster on a large
  project: `brew install ripgrep` on macOS, `pkg install ripgrep` in Termux. Without
  it, the built-in search is used.
- The effort set by `code-reader-effort` is sent to OpenAI-style models (including
  LiteLLM) and to Anthropic models. Gemini does not take it yet. A model that refuses
  the setting answers without it.
- There is no dollar budget and no price table, so `--max-budget-usd` applies to the
  CLI only.
- Progress shows the model turns, reads and searches so far, not the text as it is written.
- Like the CLI, the code is sent to the model provider.

### Where explanations are stored

Explanations live in `cache/` under the state directory, one folder per project.
Inside it, the folder tree follows the source file's path in the project:

```
cache/
└── dotfiles-3f9a2c/                          project folder: name + short hash of its root path
    ├── commits/
    │   └── 0d1c9e…/                          one folder per commit (its full SHA)
    │       ├── changed_files.org             the Changed files store of that commit
    │       ├── changed-flow.mmd              a diagram of an answer in the store
    │       └── index.json                    the explained files whose content is this commit's
    └── packages/doom_code_reader/engine/
        └── protocol.py/                      the source file, at its path in the project
            ├── .versions.json                the recent working copies of the file
            └── 3f2a…/                        one folder per content of the file (its git blob id)
                ├── source.txt                the content itself, for carrying over
                ├── whole-file-English-a1b2c3d4.org
                ├── checkout-url.mmd          a diagram that an answer links to
                └── lines-12-20-English-9e8f7a6b.org
```

The Changed files list and its answers describe a commit, so each commit has its own store,
`commits/<sha>/changed_files.org` (see "Shared across the project" under the changed files
section below). `index.json` lists the files whose content was the commit's, so that
explanations can be found from a commit. `.versions.json` lists the last ten working copies
of a file, and an older working copy is removed unless a commit names it. Each `.org` file is
one explanation, as an Org document. Its header names the project
(`#+PROJECT:`), the full cache key (`#+KEY:`) and the parts that the key was made from
(`#+KEY_PARTS:`, which the pane does not show). The eight characters in the file name
are the start of that key. The engine checks the full key before it uses a file.
A `.mmd` file is a Mermaid diagram. It sits in the same folder as the explanations, and
the answer that asked for it links to it. A flowchart's file starts with a line that selects
the ELK layout, which keeps arrow labels from overlapping; the engine writes it, not Claude.
Rendered pictures of diagrams are kept apart, in `render/` under the state directory, so the
explanation folders hold only what the engine wrote.
Press `, p` in the explanation pane to show the file's path and copy it to the clipboard.
Opening a file reads its saved explanation directly, then asks the engine to bring its Changed
files list up to date from the store. That makes no model call, but it starts the engine. Claude is
started only when it is needed: for a new explanation (`, g`), a
question, a section refresh, or a detail explanation (`, D`). `code-reader-clear-cache` removes every explanation and diagram file, in every project, after asking
yes or no.

### Exporting and importing

To take a project's saved explanations to another computer, press `, o` in the picture or in the explanation pane, or run
`M-x code-reader-export-cache`. It asks for a file name, which defaults to
`~/<project name>_explanations.zip`, and writes one zip file. If you choose a folder instead, the
file gets that default name inside the folder. An existing file is replaced only after you say yes. Nothing is written when the project has no saved explanations.

The zip holds the project's folder of the cache: every explanation and diagram, the Changed files
store and the index of each commit, the list of working copies of each file, and the text that
each explanation was made from. It also holds a small `manifest.json`. It does not hold the
rendered pictures in `render/`, or Claude's chat sessions, which belong to one computer. So the
first question on the other computer starts a new Claude session.

On the other computer, open the same project and press `, i` in the picture or in the explanation pane, or run
`M-x code-reader-import-cache`. Choose the zip file and say yes. Each explanation goes into the
folder for this computer's path to the project, and its header is changed to that path. Absolute
paths in the text, which explanations often quote, are changed to this computer's path too. Diagrams
keep their names, because their links are relative to the project. Explanations that are already
in the project are kept as they are, and only missing ones are added. If a diagram's name is taken
by a different diagram, the imported one gets a new name and its links follow it. Block and function
explanations made since the key details were added to the file header are reused on the other
computer. Older block and function explanations are asked for again once. Whole-file explanations
always work. The report says how many explanations and diagrams were added, how many were already
there, and how many were skipped.

Reopen a file after an import to see its explanation, because an open explanation is not refreshed.
An explanation is found only when the file has the same content as when the explanation was made.
A file that differs is explained again when you ask.

## Usage

| Key | Command | What it does |
|---|---|---|
| `SPC c r r` | `code-reader-show-explanation` | show the explanation in its own buffer and move the cursor there. It is reloaded from the store, not written again, and its Changed files list is brought up to date. A file with no explanation yet is explained |
| `SPC c r d` | `code-reader-show-diagram` | show the diagram and move the cursor to it, keeping its zoom. If no diagram is open, the first one under the Changed files list is drawn. When another file's explanation is shown or loaded, a picture beside it follows to that explanation's first diagram, at the same zoom and place |
| `SPC c b` | `code-reader-explain-block` | explain the active region |
| `SPC c F` | `code-reader-explain-function` | explain the function at point |

Opening a file sends its whole content to Claude once. The explanation has a
section for each top-level definition, in file order, so you scroll the source
to the part you need and the explanation follows. The result is cached, so
reopening is instant. Press `, g` to regenerate after the file changes. Files over
300 000 characters are rejected with a message. Explain a region or function
instead.

**Reading the explanation.** The right pane is an Org buffer. Each section is a
heading, and the sections start folded. `TAB` folds and unfolds the section at
point, or one line's detail item when point is on that item (from anywhere on its
line), and `S-TAB` folds or unfolds all of them. A detail item's fold is not kept when
the explanation is redrawn, for example after a question is answered.

**Asking about a section.** Under the explanation pane is a question box. Its
header shows the lines it is about: the section highlighted in the explanation,
which is the section that holds the source point. Type a question and press
`RET`. The answer is added to the explanation as a heading nested under that
section, `** Question: ...`, and the section opens to show it. The answer stays
folded until you press `TAB` on the question.

To close an empty question box without sending, press `DEL` (backspace) twice. The first press
says "Beginning of buffer"; the second closes the box. The same works for the boxes in the diagram
view.

**Asking about a line.** When the highlighted line has a detail entry (the source
point is on it, or you pointed at it in the explanation), `, a` asks about that line
instead. The header then says `About line 19 of lines 1–60`. The answer appears under
that line's entry, in a drawer. `TAB` on the question, or anywhere in its answer, folds
the answer away, and `TAB` again opens it. The answer is not a heading, because folding a
heading would hide the lines after it. `, d` on the question or its answer deletes it. `, S` with point on the line replaces all the questions about it with one question and one answer, after a yes or no (see the key list below). A full refresh (`, g`) keeps the question while its line is
unchanged, and a section refresh (`, r`) removes it. The question is kept in the cache
file, so reopening the file shows it again. `, a` in the explanation pane moves to
the box. From the box, press `ESC` and then `C-w k` to
go back. A question sends the file text and the section's lines, and Claude can
read other files in the project to answer.

**Line-by-line detail.** `, D` in the explanation pane explains the whole file in detail.
It asks yes or no first, because it takes several minutes. It adds a `** Detail explanation`
subsection to every section: each line of code in the section, top to bottom, with the
line number underneath. Each explanation is two sentences: the decision behind the line
(why it is there), then what would happen without it, so the flow of the code is clear.
The model reads the section's explanation, and it searches the project for the names a
line uses, so the reason can come from other files that use the same code. The code itself is not
repeated, because the source pane shows it, and each explanation maps to its line there. The subsection
starts folded; `TAB` opens it, and after `, D` the details are open. A section is cut into
pieces of about forty lines, and the pieces are explained a few at a time, so a long file
takes a few minutes. The top of the explanation pane shows the status:
`Detail explanation running: 2 of 9 pieces done · 41s`, or `failed` with the reason until
you try again. `, c` cancels. The details are kept in the cache file with the rest.
Pressing `, D` again replaces them. A full refresh (`, g`) keeps a section's detail while
none of its lines changed, and drops it when one did.

`, s` explains only the highlighted section in detail. It starts without a question,
because it is one section's worth of calls, and it replaces only that section's detail.

**Changed files.** Between `Data flow` and `Notes`, the explanation can list the files that
the current branch changed, compared with the repository's main branch. The main branch is the
remote's default (`origin/HEAD`), or a local `main` or `master`. The list is only the committed
changes, as a pull request shows them, and deleted files are left out. Git makes the list, not
Claude. Each file shows its name, with its full path folded under it: `TAB` opens the path, and `TAB` on the list's heading opens or folds the whole list; its files fold again when it opens.
`, D` adds the list when the explanation has none yet, and the list is shown. `, s` with point on
the list works it out again and folds every path again. A full refresh (`, g`) keeps the list and
its open paths as they were. `RET` on a file's name or its path shows that file in the source
pane, and a jump to a section brings the explained file back. When git cannot compare the branch
with a main branch, the list is left out and the warnings say why.

A question about the list, or about one of its diagrams, is also given what the other projects in
the same folder saved about their own changes, when they saved it at their current commit. A box
in a diagram that is named after one of those projects, such as "Shop Web" for `shop-web`,
is searched in that project too. Those saved answers are a guide only: the code decides. A project
gets saved answers when its Changed files list is opened at its current commit, so the list must be
opened there first.

**Asking about the change.** With point on the list, or under it, `, a` opens the question box
about the whole change, not about one file. The answer goes under the list, in a `Diagrams`
heading: each diagram the agent draws gets its own heading, and `, v` on its link line shows it. The boxes for changed files are numbered, so typing a
number opens that file, and each box shows only its file name.

The first diagram is always the flow of the change, whatever the question asks. It shows the callers
of the changed code on the left, the changed files in the middle, and the external services the code
calls on the right. Its steps are numbered in the order they run, so the first and last step are clear.
A sequence diagram numbers its messages itself; a flowchart puts the step number at the start of each
arrow's label, such as `-->|"1. Starts the run"|`. The agent is asked once more if the flow breaks these
rules. If it still does, no diagram is kept and the answer says why. A change (`, c`) to a flow is held to
the same rules, and the diagram stays as it was when a change breaks them. A box that keeps its label
and gets no new link keeps the link it had, with its number. A box that names a file but has no link is
asked for once more; if the answer still has none, the answer names the boxes and the diagram is kept.

An arrow into or out of a screen file (`.tsx`, `.jsx`, `.html`, `.vue`), or out of a box for one, says what the
reader sees. It gives the button in quotes, and the dialog or page it is in, such as
`5. Start payment setup (button "Automated payment", dialog "Process payments")`. The engine checks that each
quoted text is in the project. A label with no quoted text, or with text the project does not have, is asked
for once more. An arrow with no control can say `(page load)` or `(no button)`.

Adding a diagram folds every file of the list again, so the diagrams are in view. `, d` on an answer, or on a diagram's heading, deletes it after a yes or no, with its diagram file. `, d` on a question under a diagram's node deletes that question after a yes or no, and the diagram file stays.

**Shared across the explanations of a commit.** The list and its answers describe a commit, so
they are kept in that commit's store, `commits/<sha>/changed_files.org`, which is the single source of
truth. Every change goes into the store first, and then into the explanation that made it: a
question, a diagram change (`, c`), a question about a diagram (`, a`), `, D`, `, s`, and `, d`. A new
explanation takes the list from the store, and git is asked only when the store has no list. Opening
a saved explanation, or a file from the picture, brings its list up to date from the store, so every
explanation of the commit shows the same list and answers. `, d` removes the answer from the store and
from every explanation, so that it does not come back.

`M-x code-reader-explain-file` runs the same whole-file explanation without
opening the layout.

In the explanation pane: `RET` or click jumps to the source (on a folded detail item, `RET` opens it instead; on a file of Changed files, it shows that file in the source pane), `TAB` folds or
unfolds a section, `, g` refreshes (bypasses the cache; it asks yes or no first, because it replaces the saved file), `, r` refreshes only the
highlighted section (the lines the question box is about) and leaves the rest of
the explanation as it is, `, c` cancels, `, p` shows the explanation's cache file and copies its path, `, d` deletes the question
at point after asking yes or no (it is removed from the saved file too), `, S` replaces the questions about the highlighted line, or about the section when no line is highlighted, with one question and one answer after a yes or no (the originals are removed, the diagrams they showed are kept, and point moves to the new question), `, D` explains the whole file in detail after a yes or no (see below), `, s` explains the highlighted section in detail (on the Changed files list, it works that list out again), `, v` shows the diagram that the answer on this line links to (see [Diagrams](#diagrams)), `, m` splits the pane with a shown diagram, `, C` collapses every section (only the headings show), `, o` exports the project's saved explanations to a zip file and `, i` imports one (see [Exporting and importing](#exporting-and-importing)), `, t` toggles
the pane, `, q` closes it. A
section refresh is kept with its section, so it survives later explanations until a
full refresh (`, g`) replaces the whole explanation. It also resets the section: its
questions are removed from the explanation.
Moving the cursor from the source into the explanation pane (`C-w l`, or a click)
shows a small table of the pane's keys in a bottom panel under it. A comma shows it too, and the key after the comma runs its command. The panel also holds the question box: selecting the panel (`, j`, or `, a`) clears the table and shows the box, ready to type. The panel is on screen only while the cursor is in it, or while the key table is up; otherwise the explanation takes the whole column. The table goes away when the
cursor moves inside the pane, or when you move back to the source.

Other commands (run with `M-x`): `code-reader-cancel`,
`code-reader-clear-cache`, `code-reader-reset-session`,
`code-reader-show-status`, `code-reader-set-language`,
`code-reader-shutdown-engine`, `code-reader-export-cache`, `code-reader-import-cache`.

Closing the reader restores the original window layout.

### Diagrams

An answer can come with a Mermaid diagram. Ask for one in the question box, for example
`Please draw a sequence diagram of checkoutUrl`. Claude decides whether a question needs
a diagram: a question about a flow or a sequence gets one, and a question that a sentence
answers gets none. Every diagram is Mermaid, and an answer has at most three.

**On Android** the Android app draws the diagram. Code Reader writes a request into the render
folder, and the app, which runs in the Emacs process, draws it in its WebView and writes a PPM
picture and an SVG beside it. No Node.js or Chromium is needed. This is the default there
(`code-reader-diagram-renderer` is `auto`). The app always looks in the default state folder
(`~/.cache/doom-code-reader/`), so keep `code-reader-state-directory` at its default on Android.
Elsewhere the Mermaid CLI draws the diagram, as described below.

The answer keeps its text. Each diagram it shows gets its own node under the answer, with the
diagram's Org link in the node's heading. Questions asked about the diagram (`, a`, below) are
nested under that node:

```
*** Diagram: [[file:checkout-url.mmd][Sequence diagram of checkoutUrl]]
```

The diagram is not written into the explanation. It is a separate file,
`checkout-url.mmd`, in the same folder, so the explanation stays readable. A second
diagram with the same name gets `checkout-url-2.mmd`. Deleting the question (`, d`),
refreshing its section (`, r`), or regenerating the explanation (`, g`) removes the diagram
files that the explanation no longer links to.

Move to the line with the link and press `, v`. The Mermaid CLI draws the diagram into a
picture, and the picture replaces the explanation in the right pane. Press `, q` to go back.
The explanation is not redrawn, so its folds and cursor are where you left them. Press `, e`
in the picture to open the Mermaid source. A picture is named after its source, so it is
drawn once, and a second `, v` is instant.

Press `, m` to see the picture beside the explanation. The explanation goes on top and the picture
below, each half of the pane, with the key table under the picture. Press `, v` on another diagram's
link line to draw that diagram in the lower half. `, m` in the picture half shows the picture alone,
and `, m` in the explanation half shows the explanation alone and closes the picture. `, q` in the
picture half also closes it. In the full explanation, `, m` does nothing.

**Copying for GitHub.** Press `, x` in the picture to copy the diagram to the clipboard as a Mermaid
code block, ready to paste into a comment or a pull request description. Each element
with a code link gets a click link to its file's diff in a pull request. The commit is the one
the diagram belongs to: for a diagram of the Changed files list, the commit of its folder, and
otherwise the checked-out commit. The pull request is found with the GitHub CLI (`gh`) for that
commit, preferring an open one. If the commit is in no pull request, Code Reader asks for the
number. Elements without a code link stay plain. Mermaid draws click links only in a flowchart,
so a sequence diagram is copied without them. The program is `code-reader-diagram-gh-program`.

**Export and import.** Press `, o` in the picture to save the project's explanations to a zip file,
and `, i` to add the explanations from a zip file to this project (see
[Exporting and importing](#exporting-and-importing)).

**Diff with the main branch.** Press `, D` in the picture to mark the changes of the file it picks,
against the main branch. The file is the one of the explanation on screen, if there is one;
otherwise the one the last jump from this picture opened, by a typed number or a click; otherwise
the picture's own file. The file's buffer can be in any window, and when no window shows it, `, D`
shows it in the window a jump would use. The file must be open. The main branch is the one of the file's own git repository. Added lines get the `diff-added` face,
and removed lines appear as `diff-removed` lines above the line where they were. Unchanged lines are drawn in the theme's default text colour, so the changes stand out; changed lines keep their syntax colours. While the marks show, the section headings of the explanation
are coloured too: green for a section with an added line, red for one whose only change is removed
lines. Press `, D` again to remove the marks and the colours. The comparison is with the merge point of the main branch and HEAD, and it
includes uncommitted edits. The main branch is the remote's default branch (`origin/HEAD`, for
example `staging`), and otherwise a local `main` or `master`. Set `code-reader-diff-base` to name
it by hand. Save the file first: the marks follow the file on disk, and a buffer with unsaved
edits is refused. A buffer whose file changed on disk is refused too, because its lines would not
match the marks; revert it first.

A key table under the picture lists its keys. It goes at the next key you type, in the picture or
in the explanation, and it comes back with the picture, when `, v` or `, m` shows one. `+` and `-` zoom the picture in and out, by
25% a step, from 20% to 800%. Zooming in draws the diagram again at a higher resolution, in
the background, and the sharper picture replaces the old one when it is ready. The old one
stays on screen until then, so the first zoom-in can look soft for a few seconds. A diagram
that is very large is drawn at a lower resolution, within `code-reader-diagram-max-pixels`. At 100% the picture fills the width of the pane, and a picture
taller or wider than the pane can be moved with `h`, `j`, `k` and `l`: they move the view left,
down, up and right, and stop at the picture's edges. Zoom in to see a large diagram in
detail.

In the split, each zoom or move in the picture also moves the explanation's cursor to the answer
of the last question asked about that picture. The focus stays on the picture. In the full
picture view, the explanation is left alone.

**Clicking a part of the picture** opens the code behind it. The participants and messages of a
sequence diagram, and the nodes of a flowchart, can each have a code link. Click the part, and the
window that already shows the linked file moves to its line, with that line flashed. Otherwise the
source pane (the code window beside the explanation, wherever it is) changes to the linked file, and
the explanation above the picture switches to that file too. With no source pane, the window to the
left of the diagram shows it. The file can be any file of the project, so a message that calls into
another class opens that class.
A press or a click on the picture moves the cursor into it, even when the cursor was in the
explanation, and the explanation's key table goes. The diagram stays open and keeps the focus, so
the next click works without a key. A click on empty space in the picture's buffer only moves the
cursor there.

Claude writes the links when it draws the diagram. The engine checks each one before it is saved:
the file must be inside the project, the element must be in the diagram, and the identifier given
must be written on the line. A link that fails is left out, and the diagram keeps its other links.
Diagrams made before this change have no links, so they do not respond to clicks.

**Every arrow into code points somewhere.** An arrow into a class that the answer gave no line of
its own is linked to the line of that class, and its label gets the class's number. Such a link is
marked approximate: the message says so when you open it. An arrow with its own link opens the
line where the call is made, so a return arrow such as `CheckoutUrl` opens the call that returns
it. Arrows that point to the same line share its number.

**Opening the code from the keyboard.** Each part that has a code link shows its number in its
label, in square brackets, for example `[1] Caller` or `[2] checkoutUrl()`. In the diagram view,
type the number and press RET. When no longer number starts with what you have typed, the code
opens at once, so `3` opens straight away when there is no 30 to 39. `DEL` takes back a digit. The
numbers work before the picture has been measured, so they do not wait for the SVG.

The first click needs the diagram's SVG, which Emacs renders in the background when you press `, v`,
once for each diagram. A click made in the first seconds can report that the links are not ready.

**Changing a diagram by asking.** In the diagram view, press `, c`. The question box replaces the key
table, so you can type what to change, for example "add a retry from Caller to Service" or "make
the return arrow dashed", and press RET. The agent answers with the changed diagram, which is drawn
again in the same view. The question and its answer are added to the explanation, under the
section that holds the diagram. The diagram file is rewritten under the same name, and the version
before it is kept beside it as `<name>.previous.mmd`, so you can copy it back by hand. A change that
gives no valid diagram leaves the picture as it was, and the answer still appears in the
explanation. Press `, c` again to change the diagram once more, or `, q` to go back.

**Asking about a diagram.** In the diagram view, press `, a`. The question box is the same as for `, c`,
but the agent answers in text and the diagram is not changed. The answer is added under the
diagram's node in the explanation, and it stays there when the file is reopened. A diagram under the
Changed files list keeps its questions with its answer there, and the other explanations of the same
commit show them when they are next opened.

Install the Mermaid CLI once, with Node.js 18.19 or newer:

```sh
npm install -g @mermaid-js/mermaid-cli
```

This puts `mmdc` on your path. Mermaid CLI uses Puppeteer, which downloads a headless
Chromium on install, about 500 MB. If `mmdc` is not on `exec-path`, set
`code-reader-mermaid-command` to its full path.

The engine checks only that each diagram starts with a known Mermaid type, such as
`sequenceDiagram` or `flowchart`. Syntax errors show up when you press `, v`: the pane shows
the CLI's message. Press `, e`, fix the `.mmd` file, and press `, v` again.

### Scrolling and highlights

- Scrolling the source with the mouse or scroll keys, without moving point, moves
  the explanation pane to the section covering the middle of the visible source.
  Point in the source does not move.
- Moving point in the source marks the section that covers it with a fringe bar.
  When point enters a different section, that section is placed at the top of the
  explanation pane, even if it is already on screen, so the pane follows the cursor
  line by line. Page keys usually move point too, and then they follow the cursor the same way.
  This never calls Claude.
- Scrolling the explanation pane brings the matching source region into view and
  marks it with a bar in the left fringe.
- With a detail explanation open, a line with its own detail entry is selected on
  its own. Point on that source line highlights its entry in the explanation, and
  point on the entry marks only its source line in the source pane. The selected
  line is shown in the middle of its pane, so the lines around it are in view. `RET` on an
  entry jumps to that line alone. When the cursor moves into a section that has a
  detail explanation and the detail is folded, the detail opens, so the line is
  selected in it. A section without a detail stays as it is. Scrolling the source
  without moving point does not open anything.
- Each explanation belongs to the version of the file it was made from, and its line numbers
  refer to that version. An edit is a new version, explained from the nearest earlier one, so
  press `, g` to explain the whole file again.

## Security model

This is a comprehension tool and must not change code. Several layers enforce
that:

1. `--restricted`: the CLI removes Bash and other code-running tools, ignores
   your user, project, and local settings (so your hooks do not run), and
   confines file tools to the project directory and its sibling folders: the
   folder the project sits in (passed as `--add-dir`), so a project can read
   the other projects beside it. Not used when that folder is your home folder.
2. `--tools Read,Grep,Glob` limits the built-in tools to read-only ones.
3. `--allowedTools` pre-approves only those tools.
4. `--disallowedTools` explicitly denies Bash, Edit, Write, NotebookEdit,
   WebFetch, and WebSearch.
5. `--permission-mode dontAsk` plus `--permission-prompts none` turns any other
   request into a denial. Nothing waits for input.
6. `--dangerously-skip-permissions` is never used.

Other safeguards:

- The engine only accepts files inside the project root (after `realpath`), so
  symlinks and `..` cannot escape it.
- Subprocesses are started with argument arrays, never through a shell.
- Diagrams are text that the engine writes. Claude only returns their source, and it has no
  write tools. The Mermaid CLI draws a diagram in its default security mode, which the
  pane does not change.
- Each call has a spending cap (`--max-budget-usd`, default 1.00 USD).
- Logs record metadata only: request ids, sizes, hashes, phases. Source code is
  never logged. Note that the Claude CLI itself keeps session transcripts under
  `~/.claude`, as it does for any session.

## Engine command line

```
python3 -m engine --socket PATH --state-dir DIR [--claude-bin BIN]
                  [--drop-env VAR]... [--idle-timeout SEC]
                  [--max-budget-usd N] [--model M] [--effort low|medium|high|xhigh|max]
                  [--log-level LEVEL]
```

The engine is started by Emacs. You can run it by hand for debugging and send it
NDJSON messages with `nc -U PATH`.

## Tests

Run from this directory:

```sh
# Engine: 347 tests, including real-socket and subprocess end-to-end tests.
# They use tests/fixtures/fake_claude.py and a local proxy, so no API calls are made.
python3 -m unittest discover -s tests -t . -p 'test_*.py'

# Emacs Lisp: ERT tests (batch mode).
emacs -Q --batch -L doom/code-reader -L tests/elisp \
      -l tests/elisp/code-reader-test.el -f ert-run-tests-batch-and-exit
```

`tests/fixtures/real_stream_*.jsonl` are trimmed captures from Claude Code
2.1.330. They pin the stream-json shapes the parser depends on.

To check the real CLI, run the engine against it with
`--drop-env ANTHROPIC_API_KEY` and a small `--max-budget-usd`. With the default
`--effort low`, a 120-line file took about 20 seconds and under a cent. Without the
flag (the CLI's own default), the same file took about 100 seconds and roughly 3 cents.

## Layout

```
engine/            Python daemon (protocol, orchestration, CLI adapter, cache, org.py)
  claude/          CLI discovery, argv, runner, stream parser, session store
  api/             model API backend: routing and keys, read-only tools, answer loop, provider adapters
  context/         source window and numbering
  models/          request validation, response validation, JSON schema
  prompts/         Markdown prompt templates (read-only charter + per-task)
  diagrams.py      Mermaid diagrams in answers: checks, file names, links
  changed_files.py Files the branch changed, compared with the main branch (git)
doom/code-reader/  Emacs Lisp frontend
  code-reader-diagram.el  shows a linked diagram (v), renders it with mmdc, back with q
  code-reader-diff.el     marks the changes against the main branch (D in the picture)
tests/             Python unit and pipeline tests, fake CLI, ERT tests
PROTOCOL.md        wire contract between Emacs and the engine
```

## Troubleshooting

- **"the Claude Code CLI could not be found"**: set `code-reader-claude-command`,
  or use a model with a provider in front of it (see [Model APIs and Android](#model-apis-and-android)).
- **"set DOOM_CODE_READER_MODEL_KEY"** (or `LITELLM_API_KEY`): the key for the
  model's provider is not in the environment the engine started with.
- **"the question used more than … tokens"**: ask a narrower question, or point
  the reader at fewer folders.
- **"Credit balance is too low"**: the API key in your environment is out of
  credit. Keep `code-reader-claude-env-remove` at its default, or fix the key.
- **Line numbers in an explanation look wrong**: the file changed since the
  explanation was made. Press `, g` to regenerate it.
- **Engine problems**: check `code-reader-state-directory/engine.log`, and the
  `*code-reader-engine*` buffer for stderr.
- **Sessions behave oddly**: `code-reader-reset-session` forgets the Claude
  session for the current project.
- **Explanations from before the Org format**: they were JSON, or sat in hash-named
  folders. The engine ignores them. Questions asked before the change are not carried over. Run
  `code-reader-clear-cache` to delete the old files, then press `, g` to explain again.
- **"explanation is no longer cached"**: the cache was cleared after the explanation
  was shown. Press `, g` to explain the file again.
- **"could not find mmdc" or "was not found"**: install the Mermaid CLI (see
  [Diagrams](#diagrams)), or set `code-reader-mermaid-command` to its full path.
- **The pane shows "Could not render ... with mmdc"**: the diagram has a syntax error.
  Press `, e`, fix the `.mmd` file, and press `, v` again. The picture is drawn again, because
  its name depends on the source.
- **The numbers do not show on the picture**: Claude did not number the parts, or the number is
  not on the line of its part, and the engine dropped that link. Ask the question again. If the
  picture shows an error, the number keys still work, but the numbers are not drawn.
- **A click on the diagram says the links are not available**: the diagram has no code links, or
  its SVG could not be read. The message gives the reason. An older diagram has no links, and a
  new one can be made by asking the question again.
- **A click opens the wrong line**: the engine checks that the symbol is on the line, but not that
  the line is the right code. Ask again, or fix the `%% jump` line in the `.mmd` file.
- **A question that needed a diagram got only text**: Claude decides when a diagram is
  worth it. Ask for it directly, such as "draw a sequence diagram of X".
- **An answer under the Changed files list says "No flow diagram was kept"**: the agent drew the
  flow of the change, but it broke a rule after it was asked again. The answer says which rule, such
  as a missing step number. Ask the question again, or ask for the flow in other words.
- **A change under the Changed files list says "The diagram is unchanged"**: the changed diagram broke a
  flow rule after the agent was asked again, so the file was left as it was. The answer says which rule.
- **An answer under the Changed files list says "Some diagram details are missing"**: a box that names a file
  has no link, a link did not match the project, an arrow out of a screen names no button, dialog or page, or
  a quoted text is not in the project. This holds even after the agent was asked again. The diagram is kept,
  and the note names the boxes, links or texts. Ask for the change again, or add the link by hand in the
  `.mmd` file.

## Roadmap

- **Phase 1 (this version)**: two-pane view, synchronized scrolling,
  explain whole file/block/function, configurable explanation language, cache, sessions, cancellation.
- **Phase 2**: tree-sitter for exact function and class ranges, LSP symbol
  resolution, dependency discovery, progressive context.
- **Phase 3**: call tracing (`trace_call`), data-flow tracing, class/file/project
  explanations, free-form questions.
- **Phase 4**: persistent sessions, streaming polish, better error recovery.

Not yet implemented: Phase 2 and 3 commands, and `SPC c t` / `SPC c a` bindings.
