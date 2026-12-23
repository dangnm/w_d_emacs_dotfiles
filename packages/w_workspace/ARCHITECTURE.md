# w-workspace: Architecture

**Status:** Implemented in `w-workspace-*.el` with ERT tests. Wired into `config.org` (section 9). This document matches the code. Requirement IDs (FR-x, NFR-x, D-x) refer to `REQUIREMENTS.md`. Where the implementation differs from the first draft, the text says so.

## 1. Overview

```mermaid
flowchart LR
  subgraph cfg["config.org (Doom)"]
    keys["SPC p p and the SPC l hydra"]
    load["use-package w-workspace<br/>then w-workspace-mode 1"]
  end
  subgraph pkg["packages/w_workspace"]
    main["w-workspace.el<br/>commands, live list, timer, mode"]
    session["w-workspace-session.el<br/>switch, save, restore, show"]
    merge["w-workspace-merge.el<br/>duplicate perspectives"]
    panes["w-workspace-panes.el<br/>code-reader panes"]
    store["w-workspace-store.el<br/>layout paths, atomic write, read"]
    project["w-workspace-project.el<br/>folder identity and labels"]
  end
  subgraph ext["Packages it uses"]
    persp["persp-mode<br/>perspectives, savelists, hooks"]
    pf["projectile<br/>known projects, project root"]
    cr["code-reader, optional at runtime<br/>saved explanations, panes"]
  end
  disk[("layout and pane files<br/>on disk")]

  keys --> main
  load --> main
  main --> session
  main --> merge
  main --> store
  main --> project
  merge --> session
  merge --> project
  session --> panes
  session --> store
  session --> project
  panes --> store
  panes --> project
  store --> project
  main --> persp
  session --> persp
  store --> persp
  project --> pf
  session --> pf
  panes -.-> cr
  store --> disk
```

Solid arrows are a `require` or a call between modules. Dashed arrows are used only when code-reader is loaded.

Hooks, timers and the disk layout are in sections 4 and 5.2. The flows are in section 3.7.

Principle: the package adds identity and persistence on top of persp-mode and projectile. It does not replace either.

## 2. Files

```
packages/w_workspace/
  REQUIREMENTS.md
  ARCHITECTURE.md
  w-workspace.el            entry point: the mode, the commands, the list for SPC l
  w-workspace-project.el    pure logic: folder identity, candidates, labels
  w-workspace-store.el      file I/O: layout paths, atomic write, safe read
  w-workspace-session.el    persp-mode glue: switch, save, restore, save filter, hooks
  w-workspace-panes.el      code-reader panes: record on save, reopen on restore
  w-workspace-merge.el      duplicate groups, plan, confirmation, merge
  tests/elisp/w-workspace-test.el   ERT tests (30)
```

The arrows in section 1 are the `require` edges and the calls between modules. There are no cycles. For example, `w-workspace-session` does not require `w-workspace-merge` or `w-workspace`.

Public prefix: `w-workspace-` (feature `w-workspace`). Internal helpers use `w-workspace--`.

## 3. Components

### 3.1 `w-workspace-project.el` (pure)

Covers FR-1 to FR-5. Depends on projectile only for the candidate list.

- `(w-workspace-key PATH)` returns the folder identity: `expand-file-name`, then `file-truename` (resolves symlinks), then the trailing slash removed. The result keeps its case, for display.
- `(w-workspace-compare-form KEY)` returns the form used for comparison: lower case on macOS and Windows, unchanged elsewhere.
- `(w-workspace-same-folder-p A B)`, `(w-workspace-inside-p PATH ROOT)` and `(w-workspace-dedupe PATHS)` use the comparison form.
- `(w-workspace-candidates)` returns the list `SPC p p` offers today: `projectile-relevant-known-projects` (checked in the source: this is what `projectile-switch-project` uses), plus the current project if there is one. Folders that no longer exist are dropped (FR-5), and duplicates are removed (FR-1, FR-2).
- `(w-workspace-labels KEYS)` returns an alist `(KEY . LABEL)`. A label starts as the folder name. Labels shared by two or more items each gain one more parent component, and this repeats until every label is unique. A label stops growing at the full path.

  | Key | Round 1 | Final |
  |---|---|---|
  | `~/projects/keypay-dev` | `keypay-dev` | `keypay-dev` |
  | `~/projects/employment-hero` | `employment-hero` (shared) | `projects/employment-hero` |
  | `~/workspace/employment-hero` | `employment-hero` (shared) | `workspace/employment-hero` |

  Labels depend on which items are in the list at the time (decision D5).

### 3.2 `w-workspace-store.el` (file I/O)

Covers FR-15, FR-16, FR-25.

- `(w-workspace-store-file KEY)` returns `<persp-save-dir>/projects/<basename>-<hash>.eld`. It normalises its argument with `w-workspace-key`. `<basename>` is the folder name with characters outside `[A-Za-z0-9._-]` replaced by `_`. `<hash>` is the first 10 characters of the SHA-1 of the comparison form. The same folder always maps to the same file. There is no index file.
- `(w-workspace-store-write FILE WRITER)` calls `WRITER` with a temporary name `FILE.tmp-<pid>`, then renames it over `FILE`. If `WRITER` fails, the temporary file is deleted and `FILE` is untouched.
- `(w-workspace-store-read FILE)` returns the savelist, or `nil` when the file does not exist. A file that cannot be read, or that is not a non-empty list of `def-persp` forms, is renamed to `FILE.bad`, a message is shown, and `nil` is returned (FR-16).

The layout file is the persp-mode savelist for one perspective, written with `persp-save-to-file-by-names`.

### 3.3 `w-workspace-session.el` (persp-mode glue)

Covers FR-6 to FR-14.

**Identity.** A perspective that a folder owns is named by the folder's key. The name is the identity, so no persp parameter is needed. Its name is also saved inside the layout file, so the identity survives a restart. A perspective whose name is not a folder (for example a bare `keypay-dev` made before this package) is matched by the folder that most of its file buffers belong to (section 3.5). The `none` perspective never belongs to a folder.

**Live lookup.** `w-workspace-session-live-folders` returns `(KEY . NAME)` for each live perspective that belongs to a folder. `w-workspace-session-find` returns the name for one folder.

**Switching.** `w-workspace-session-activate KEY`:

1. If a live perspective for the folder is already current, do nothing. A switch would run the save hook on that perspective, which can rename it, and the old name would then be gone. This was a bug found by the tests.
2. If a live perspective exists, switch to it (FR-6).
3. Otherwise, if a layout file keeps at least one file or dired buffer of the folder, restore it into a perspective named `KEY`, then switch (FR-7). See section 5.3. A layout file that keeps nothing is not loaded.
4. Otherwise, create an empty perspective named `KEY` and switch to it.
5. Then `w-workspace-session--present KEY` runs. It replaces each window that shows a file or dired buffer from another folder with the perspective's own buffer for `KEY`, or `*scratch*` if it has none (FR-26). Foreign buffers are hidden, not killed or removed from the perspective. If the perspective still holds no file or dired buffer of `KEY`, `projectile-find-file` runs in the folder (FR-8).

`w-workspace-switch-live` (the `SPC l` list) uses step 5 for the perspective it makes current, so both entry points follow the same rule.

**Save.** `w-workspace-session-save NAME`:

- `persp-save-state` runs first. It captures the live window layout into the perspective. Without it, the saved window configuration is empty (spike S8).
- A perspective whose name is not the folder key is renamed to the key when that name is free (adoption). If the key is already taken by another perspective, this one is a duplicate and is not saved. Merge handles it.
- The file is written by `w-workspace-store-write`, with `persp-save-to-file-by-names`.

**Save filter.** `w-workspace-session--save-filter` is added at the front of `persp-save-buffer-functions`. It acts only while `w-workspace--save-root` is bound, which is only during the package's own saves. During a save it returns `'skip` for any buffer that is not a file inside the folder and not a dired buffer inside it (FR-11, FR-12, D1, D2). Otherwise it returns `nil`, so persp-mode's own functions handle the buffer. persp-mode's own save commands are not affected.

**Hooks.** The before-switch hook saves the perspective being left (FR-10, see S1). The exit hook and the timer call `w-workspace-save-all`.

### 3.4 `w-workspace-merge.el` (duplicates)

Covers FR-17 to FR-21.

- `(w-workspace-merge-groups)` groups the live perspectives by folder and returns the groups with two or more names.
- `(w-workspace-merge-plan NAMES)` returns a plist. `:kept` is the perspective with the most live file buffers (D6). On a tie, the first one wins. `:removed` is the others. `:moves` counts the buffers that will move.
- `(w-workspace-merge-duplicates)` asks `y-or-n-p` once per group. The question names the perspectives, how many buffers move, and which window layout is dropped (FR-18). On yes, `w-workspace-merge--apply` runs:
  1. move each buffer of a removed perspective that the kept one does not have, with `persp-add-buffer`;
  2. if the current perspective is being removed, switch to the kept one first. persp-mode leaves no current perspective after killing the current one (spike S4);
  3. kill each removed perspective with `persp-kill` and `DONT-KILL-BUFFERS` set to `t`. No buffer is closed (FR-19);
  4. save the kept perspective (which also adopts the folder name).
- `w-workspace-live-items` (in `w-workspace.el`) shows a message that suggests the merge command when duplicates exist (FR-20). It never merges.

### 3.5 Folder of a perspective without a folder name

Used by identity, merge and FR-21:

1. Collect the live file buffers of the perspective, and the project root of each one (`projectile-project-root`, resolved with `w-workspace-key`).
2. Count the buffers per root.
3. The folder is the root that holds **more than half** of the file buffers. With no such root, the perspective has no folder and is left alone. The majority rule keeps a mixed perspective from being taken for a project.

### 3.6 `w-workspace.el` (entry point)

- `w-workspace-switch` (`SPC p p`): `completing-read` over the labels from `w-workspace-labels`. The chosen label is mapped back to its key with `rassoc`, then `w-workspace-session-activate` runs.
- `w-workspace-live-items`: one `(LABEL . PERSP-NAME)` per folder with a live perspective. Used by the `SPC l` hydra.
- `w-workspace-save-all`: saves every perspective that has a folder.
- `w-workspace-mode` (global minor mode): on, it runs `persp-mode`, sets `persp-auto-save-opt` to 0 (D3, the old value is kept), adds the before-switch hook, the save filter and the exit hook, and starts the timer (D4, `w-workspace-save-interval`). Off, it removes all of these and restores the old `persp-auto-save-opt`.

### 3.7 Flows

These diagrams follow the code. Each one names the functions described in sections 3.3 to 5.4.

#### SPC p p

`w-workspace-switch`, then `w-workspace-session-activate`. The present step runs in every branch.

```mermaid
flowchart TD
  start(["SPC p p runs w-workspace-switch"]) --> pick["Labels from projectile known projects and the current root, then completing-read"]
  pick --> live{"A live perspective exists for this folder?"}
  live -- "yes, already current" --> present["Show the layout: replace windows that show another folder's files"]
  live -- "yes, another one" --> sw["persp-switch to it"]
  sw --> present
  live -- "no" --> keep{"Layout file keeps a file or dired buffer of this folder?"}
  keep -- yes --> load["Load the layout into a perspective named by the folder key, then persp-switch"]
  load --> panes["Reopen the code-reader pane, if its explanation is cached"]
  panes --> present
  keep -- no --> empty["persp-switch creates an empty perspective"]
  empty --> present
  present --> own{"Holds a file or dired buffer of this folder?"}
  own -- no --> find["projectile-find-file in this folder, the prompt a new project gets"]
  own -- yes --> shown(["Layout shown"])
  find --> shown
```

#### Save

Triggers: leaving a perspective (the before-switch hook saves that one), Emacs exit, the timer, `SPC l s`, and `SPC l d`. `SPC l d` saves all layouts before it closes one. Save-all runs the guarded save for every perspective. Merge also saves the kept perspective at the end.

```mermaid
sequenceDiagram
  participant Trig as Trigger
  participant Sess as w-workspace-session
  participant Persp as persp-mode
  participant Store as w-workspace-store
  participant Panes as w-workspace-panes

  Note over Trig: leaving a perspective, Emacs exit, timer, SPC l s, SPC l d
  Trig->>Sess: guarded save of NAME (save-all runs this for every perspective)
  Sess->>Persp: find perspective NAME and its folder ROOT
  alt NAME belongs to no folder
    Note over Sess: nothing is saved
  else NAME is ROOT, or ROOT is a free name
    opt NAME is not ROOT
      Sess->>Persp: rename NAME to ROOT (adopt)
    end
    alt holds a live file or dired buffer inside ROOT
      Sess->>Persp: persp-save-state (capture the window layout)
      Sess->>Store: write layout file to a temp file, then rename it
      Store->>Persp: persp-save-to-file-by-names (save filter skips buffers outside ROOT)
      Sess->>Panes: write panes file from the window state
    else nothing to keep
      Note over Sess: previous layout file is kept
    end
  else ROOT is taken by another perspective
    Note over Sess: duplicate, left for merge
  end
```

#### Restore

Used by `SPC p p` for a folder that is not live. `SPC l` only switches to a live perspective and then runs the present step, so it never restores.

```mermaid
sequenceDiagram
  participant User as SPC p p
  participant Sess as w-workspace-session
  participant Store as w-workspace-store
  participant Persp as persp-mode
  participant Panes as w-workspace-panes
  participant CR as code-reader

  User->>Sess: activate KEY
  Sess->>Persp: is there a live perspective for KEY
  alt live and already current
    Note over Sess: nothing to switch
  else live, not current
    Sess->>Persp: persp-switch to it
  else not live
    Sess->>Store: read the layout file for KEY
    Store-->>Sess: savelist, or nothing (a bad file is renamed to .bad)
    Sess->>Sess: keep files and dired buffers inside KEY, rewrite window layout, count missing files
    alt at least one buffer was kept
      Sess->>Persp: persp-load-from-file-by-names into a perspective named KEY
      Sess->>Persp: persp-switch to KEY
      Sess->>Panes: reopen KEY
      Panes->>Panes: read the panes file
      Panes->>CR: code-reader-cache-find (saved explanation only, no Claude call)
      opt explanation is cached
        Panes->>CR: code-reader-open in the file buffer
        opt pane had a diagram
          Panes->>CR: code-reader-show-diagram
          Note over Panes: then poll every 0.2 s, up to 60 s
          Panes->>CR: code-reader-diagram-toggle-split, once the picture is drawn
        end
      end
    else nothing kept
      Sess->>Persp: persp-switch to KEY, which creates an empty perspective
    end
  end
  Sess->>Sess: present step replaces windows showing another folder's files
  opt holds no file or dired buffer of KEY
    Sess->>Sess: projectile-find-file in KEY
  end
```

## 4. Hooks and timers

| When | Hook or API | Action | Requirement |
|---|---|---|---|
| Leaving a perspective | `persp-before-switch-functions` | Save the perspective being left (it is still current, S1) | FR-10 |
| Emacs exit | `kill-emacs-hook` | `w-workspace-save-all` | FR-10 |
| Every N seconds (default 600) | `run-with-timer` | `w-workspace-save-all` | FR-10, D4 |
| Any save made by this package | `persp-save-buffer-functions` (first) | `'skip` for buffers outside the layout | FR-11, FR-12 |
| Choosing a project | `w-workspace-switch` | Activate by folder key | FR-6 to FR-8 |

## 5. Data and persistence

### 5.1 Perspective name

A perspective that a folder owns is named by the folder key (the full real path). Bare names such as `keypay-dev` keep working until a save adopts them and renames them to the key.

Consequence: if the bare-named perspective is still open and a second perspective is later created with the key name, leaving the bare-named one does not rename it (the name is taken). Both survive as duplicates, and the merge command resolves them. The tests use this order.

### 5.2 Layout file

```mermaid
flowchart LR
  base[("persp-save-dir<br/>Doom data folder for workspaces")] --> dir["projects/"]
  dir --> layout["BASENAME-HASH.eld<br/>layout: one persp-mode savelist per folder"]
  dir --> panes["BASENAME-HASH-panes.eld<br/>code-reader panes: plists of file and diagram flag"]
  dir --> tmp["BASENAME-HASH.eld.tmp-PID<br/>exists only while a write is in progress"]
  dir --> bad["BASENAME-HASH.eld.bad<br/>an unreadable layout, kept for inspection"]
```

`BASENAME` is the folder name with unsafe characters replaced, and `HASH` is the first ten characters of the SHA-1 of the folder identity. The panes file is described in section 5.4.

Contents: the persp-mode savelist for one perspective. Its name inside the file is the folder key. The file name comes from the folder (section 3.2), so no index is needed.

### 5.3 Restore: filtering the savelist

Restore does not rely on the save filter alone, because files written by older code or by hand may hold placeholders. `w-workspace--restore` does this before loading:

1. Read the savelist (section 3.2).
2. Keep a `def-buffer` only if it is a file that exists inside the folder, or a dired buffer inside the folder. Count the file buffers whose file no longer exists.
3. Rewrite each window configuration (`def-wconf`). Any `(buffer NAME ...)` leaf whose buffer was not kept is changed to show the fallback buffer: the first kept file buffer, else the first kept buffer, else `*scratch*` (D7). Entries for dropped buffers are removed from each window's `prev-buffers`.
4. Load the filtered savelist with `persp-load-from-file-by-names`, passing `nil` as the file name and the savelist directly.
5. Show a message with the missing-file count when it is not zero (FR-13).

Step 3 is needed because window restore reopens a dropped file from disk, or creates an empty buffer for a missing one (spikes S3 and S7). Rewriting the window configuration is what keeps restore deterministic.

A `(buffer NAME ...)` leaf whose name starts with `*code-reader` gets `*scratch*`, not the fallback file. A source file there would show the same file twice. Section 5.4 reopens the pane when it can, and the window keeps `*scratch*` when it cannot.

### 5.4 code-reader panes (`w-workspace-panes.el`)

A code-reader explanation and its diagram are not files, so the layout file does not hold them. They are kept in a second file beside the layout: `<persp-save-dir>/projects/<basename>-<hash>-panes.eld`, a list of plists `(:file FILE :diagram BOOL)`.

**Record (save).** After `persp-save-state`, the perspective's window state (`persp-window-conf`) is read for `(buffer NAME ...)` leaves. A name that is a code-reader explanation buffer, whose file is inside the folder, becomes one pane. `:diagram` is true when the diagram buffer `*code-reader diagram: <basename>*` is in the same window state. Only the first pane is kept, because code-reader shows one explanation at a time. The file is written with `w-workspace-store-write`, together with the layout file.

**Reopen (restore).** After the layout is loaded and switched to, `w-workspace-panes-reopen` runs:

1. Read the first pane. Stop if the file is not open.
2. Stop unless `code-reader-cache-find` finds a saved explanation for the file. Nothing is generated. This is the rule that keeps Claude out of restore.
3. Call `code-reader-open` in the file's buffer. This builds code-reader's two panes. It reads the saved explanation, and sends one `sync_changed` request to the local engine. The engine's handler for that request calls no model and does not read the source (`engine/orchestrator.py`, `_run_sync_changed`).
4. If the pane had a diagram, call `code-reader-show-diagram`. That replaces the explanation in its window. Then, once the picture is drawn, call `code-reader-diagram-toggle-split` (code-reader's `m` key) to put the explanation back above it. The wait is a timer that polls every 0.2 s for up to 60 s, so Emacs is never blocked.

Stopping at step 2 leaves the window on `*scratch*`, as section 5.3 provides (option 2 in the decision).

Limits, to check in the GUI test:
- `code-reader-open` builds code-reader's own layout, so other windows of the same layout may be replaced. Shells and magit buffers are not restored in any case (REQUIREMENTS.md, out of v1).
- The diagram reopened is the explanation's first diagram, as `code-reader-show-diagram` picks it. A different picked diagram is not restored.
- The position and scroll of the explanation are not restored.
- A diagram shown without its explanation is not recorded, because the explanation is the anchor.
- Layouts saved before this change have no `-panes.eld` file. Their code-reader windows fall back to `*scratch*`. Open the pane again and save once to record it.

## 6. Failure modes

| Failure | Behaviour |
|---|---|
| Layout file is unreadable | Renamed to `.bad`, message shown, project opens empty (FR-16) |
| Layout file names a file that has since been deleted | Left out, counted, and the count is reported (FR-13) |
| Window configuration names a left-out buffer | Redirected to the fallback buffer (section 5.3, D7). A code-reader pane gets `*scratch*` instead (section 5.4) |
| code-reader pane has no saved explanation, or code-reader is not loaded | Not reopened. Its window keeps `*scratch*`. Nothing is generated (section 5.4, FR-27) |
| Pane file is unreadable | Ignored. The layout still loads, with no pane reopened (section 5.4) |
| A window of a loaded layout shows another folder's file | Replaced with the project's own buffer, or `*scratch*`. The foreign buffer is hidden, not killed (FR-26) |
| A layout holds no file of its folder when loaded | `projectile-find-file` runs in the folder, as for a new project (FR-8) |
| Project folder was deleted | Hidden from the lists (FR-5). Calling `w-workspace-session-activate` on it directly is not guarded yet |
| Emacs crashes mid-session | Layout is as of the last save. The timer (D4) limits the loss |
| Crash while writing a layout | Temporary file plus rename: the old file survives (FR-15) |
| Crash between the layout write and the panes write of one save | The two files can disagree until the next save. A stale pane is reopened only if its explanation is still cached. Nothing is lost |
| Two Emacs instances on one machine | Last save wins. Not handled in v1 |
| Two files with the same name in one layout | persp-mode renames the second on restore. Not specially handled in v1 |
| Two folders differing only by case, on a case-sensitive macOS volume | Treated as one folder. Rare, accepted (NFR-5) |
| Perspective with no folder | Not saved (section 3.5) |
| Duplicate perspectives | Listed once per folder. The merge command resolves them (FR-17 to FR-20) |

## 7. Testing

`tests/elisp/w-workspace-test.el`, 30 ERT tests. Run from `packages/w_workspace`:

```
emacs -Q --batch -L <persp-mode.el> -L <projectile> -L . -L tests/elisp \
  -l tests/elisp/w-workspace-test.el -f ert-run-tests-batch-and-exit
```

Each test builds its own temporary folders and layout directory. It rebinds `persp-save-dir` and `projectile-known-projects`, so the real caches are not touched.

- **Identity and labels:** trailing slash, symlink, same name in two places stays separate, unique name keeps the plain label, labels grow until unique.
- **Candidates:** one item per folder, folders that no longer exist are dropped.
- **Layout file:** same name for the same folder, unsafe characters replaced.
- **Save filter:** file inside, file outside, `*fake-shell*`, dired inside, and no effect outside a save.
- **Folder of a perspective:** a perspective outside any project is not saved, and a mixed perspective has no folder.
- **Round trip:** save on leaving, kill, activate again. Buffers and windows come back. The outside file and the shell do not.
- **Missing file:** skipped with a message. No empty placeholder.
- **Corrupt file:** renamed to `.bad`, project opens empty.
- **Live switch:** no prompt when the layout holds a file of its folder, and no rename when the target is already current.
- **Foreign file:** a layout with only another folder's file asks for a file of its own. A window showing another folder's file is replaced, in both `SPC p p` and the `SPC l` list. The foreign buffer is still alive afterwards. A mixed layout keeps its own files and drops the foreign window.
- **Empty restore:** a saved layout whose files are all gone asks for a file, as a new project does.
- **code-reader pane recorded:** an explanation on screen is saved as a pane for its file. The stubs stand in for code-reader, so no engine runs.
- **code-reader pane reopened:** with a saved explanation, `code-reader-open` runs once, and the diagram is drawn only when it was in the layout. Nothing else is called.
- **No saved explanation:** nothing is reopened, and the window shows `*scratch*`.
- **Diagram split:** the split is made once the picture is drawn, and only then.
- **Legacy perspective:** matched by its buffers and renamed on leaving.
- **Live items:** one item per folder, and the duplicate message.
- **Merge:** nothing moves on no, buffers move on yes, the kept perspective stays current.
- **Mode:** installs and removes its hooks, sets and restores `persp-auto-save-opt`.

A check in a throwaway daemon ran the real code-reader on a real saved explanation and diagram. The layout that was on screen before the save came back, with the explanation above the diagram. The only request sent to the engine was `sync_changed`. No find-file prompt appeared. The source file was unchanged. The layout store was redirected to a scratch folder.

A separate check ran two Emacs processes: one saved on exit, the other restored into a fresh session with no find-file prompt. This covers the real restart case that the single-process tests simulate.

## 8. Spike results (persp-mode 3.0.9, Emacs 31.1)

The spike ran in a throwaway directory, not in the user config. Results are from running the code, not only from reading it.

| ID | Question | Result | Effect on the design |
|---|---|---|---|
| S1 | Is the perspective being left still current when `persp-before-switch-functions` runs? | Yes. Target `S1-B` while current is `S1-A` | Save-on-leave works as designed |
| S2 | What does `persp-load-from-file-by-names` do? | Creates the perspective, does not switch, and reloading the same name does not add a second one. A `nil` hash table argument is an error | Load first, then switch. Pass `*persp-hash*` explicitly |
| S3 | What happens to a window whose file buffer was left out? | Window restore reopened the file from disk | Window configurations are rewritten before loading (5.3) |
| S4 | After killing the current perspective, which is current? | None (nil) | Merge switches to the kept perspective first |
| S5 | Does a save-time skip remove the buffer from the saved window configuration? | No. The window state still names the skipped buffer | Rewrite on restore, not only on save |
| S6 | Which list does `SPC p p` use? | `projectile-relevant-known-projects` | Candidates use the same list |
| S7 | What does a missing file in the layout restore as? | An empty buffer with the same name, plus a warning | Missing files are filtered on restore and counted |
| S8 | Is the window layout captured without `persp-save-state`? | No. The saved `def-wconf` is `nil` | Save calls `persp-save-state` first |
| S9 | Does `persp-kill` leave buffers alive? | Yes, unless killed explicitly | Tests kill buffers explicitly before restore |
| S10 | Why does `persp-mode` fail in batch Emacs? | It needs `bytecomp` loaded first, and an explicit `persp-switch` to get a current perspective | Environment only. The package and tests load `bytecomp` first. Doom already does this |

Findings found while implementing, beyond the spike:

- Saving adopts a bare name to the folder key when the key is free. So a duplicate has to be created in a specific order (5.1).
- Stubbing `message` in a test makes Emacs native-compile a trampoline. This fails here, so the tests read `*Messages*` instead.

## 9. Integration with `config.org` (done, untested in the GUI)

The "Workspace (PERSP MODE) config" section of `config.org` does this:

1. Loads the package with `use-package w-workspace`, `:load-path` set from `w-dotfiles-folder-path`, the same way fzf is loaded, and enables `(w-workspace-mode 1)`. The mode sets `persp-auto-save-opt` to 0 (D3). `persp-auto-resume-time` stays at `-1`.
2. `SPC p p` is bound to `w-workspace-switch`, in the "Layouts" section next to `SPC l`.
3. The `SPC l` hydra title and the number keys use `w-workspace-live-items`. The number keys switch by the item's key, through `w-workspace-switch-live`, not by list position. `n` and `p` are unchanged.
4. `l` picks a layout by its label. `d` saves and closes one layout picked by label; the layout file stays on disk. It refuses to close the only open layout, because that would leave no current perspective. `s` saves every layout. `r` is unchanged.
5. The unused `w/ivy-persp-switch-project` helper is removed, along with the single-file save and load helpers (`w/persp-save-state-to-file`, `w/persp-load-state-from-file`) and the `L` key. Layouts are now saved per folder and restored by `SPC p p`.

Doom sets `persp-save-dir` in its own persp-mode config, which runs after the `:init` block. So the layout files go under Doom's workspaces data folder, in `projects/`. `(w-workspace-store-directory)` shows the exact path.

Changes made while wiring, found by the wired-config check:

- `w-workspace--enable` undoes the previous enable first, so enabling again (for example on `SPC h r r`) keeps one timer and the original autosave setting.
- A perspective with no live file or dired buffer in its folder is not written. The previous layout file is kept, with no message. persp-mode writes nothing for an empty savelist, and an empty one was not worth replacing the last useful layout.
- `w-workspace-store-write` renames the temporary file only if the writer created it.

