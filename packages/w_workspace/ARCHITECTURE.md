# w-workspace: Architecture

**Status:** Draft for confirmation. Matches `REQUIREMENTS.md`. Requirement IDs (FR-x, NFR-x, D-x) refer to that file.

## 1. Overview

```
  SPC p p ──────► w-workspace-switch ─────────────┐
                                                  ▼
  SPC l hydra ──► live items (same labels) ──► w-workspace-project
                                                  │  folder identity, candidates, labels
                                                  ▼
                                          w-workspace-session
                                          │  switch, save, lazy restore, save filter, timer
                                          │
                 persp-mode  ◄────────────┤     w-workspace-store
                 (live perspectives,      └───► layouts/projects/<name>-<hash>.eld
                  window configs)

  w-workspace-merge ──► project + session   (duplicates; asks before moving any buffer)
```

Principle: the package adds identity and persistence on top of persp-mode and projectile. It does not replace either.

## 2. Files

```
packages/w_workspace/
  REQUIREMENTS.md
  ARCHITECTURE.md
  w-workspace.el            entry point: requires the parts, defines the commands
  w-workspace-project.el    pure logic: folder identity, candidates, labels
  w-workspace-store.el      file I/O: layout paths, atomic write, safe read
  w-workspace-session.el    persp-mode glue: switch, save, restore, save filter, timer
  w-workspace-merge.el      duplicate groups, plan, confirmation, merge
  tests/elisp/w-workspace-test.el
```

Dependencies, with no cycles:

```
w-workspace.el ──► merge ──► session ──► store ──► project
                              └────────────────────► project
```

Public prefix: `w-workspace-` (feature `w-workspace`). Internal helpers use `w-workspace--`.

## 3. Components

### 3.1 `w-workspace-project.el` (pure)

Covers FR-1 to FR-5. Depends on nothing else in the package.

- `(w-workspace-key PATH)` returns the folder identity. Steps: `expand-file-name`, then `file-truename` (resolves symlinks), then `directory-file-name` (drops the trailing slash). The result keeps the original case, for display.
- `(w-workspace-same-folder-p A B)` compares two keys. On macOS and Windows it compares case-insensitively. Everywhere else it compares exactly.
- `(w-workspace-candidates)` returns the project list. It is projectile's known-projects list, plus the current project root if there is one. Each entry is turned into a key, folders that no longer exist are dropped (FR-5), and duplicates are removed with `w-workspace-same-folder-p`. The first occurrence wins.
- `(w-workspace-labels KEYS)` returns an alist of `(key . label)`. Algorithm:
  1. Start with every label as the last component of the path (`keypay-dev`).
  2. For every label that is shared by more than one key, add one more parent component to those keys only.
  3. Repeat until all labels are unique. If the path runs out of components, use the full path.

  Worked example:

  | Key | Round 1 | Round 2 (final) |
  |---|---|---|
  | `~/projects/keypay-dev` | `keypay-dev` | `keypay-dev` |
  | `~/projects/employment-hero` | `employment-hero` (shared) | `projects/employment-hero` |
  | `~/workspace/employment-hero` | `employment-hero` (shared) | `workspace/employment-hero` |

  Labels depend on which items are in the list at that moment. This is decision D5.

### 3.2 `w-workspace-store.el` (file I/O)

Covers FR-15, FR-16, FR-25.

- `(w-workspace-store-file KEY)` returns the layout path: `<persp-save-dir>/projects/<basename>-<hash>.eld`.
  - `<basename>` is the folder name with any character outside `[A-Za-z0-9._-]` replaced by `_`.
  - `<hash>` is the first 10 characters of `(secure-hash 'sha1 COMPARE-KEY)`. The compare key is the lowercased key on macOS and Windows, and the key itself elsewhere, so the same folder always maps to the same file.
  - There is no index file. The file name is computed from the folder, so nothing can get out of sync.
- `(w-workspace-store-write FILE PERSP-NAME)` writes to `FILE.tmp-<pid>` first and then calls `rename-file` with `OK-IF-EXISTS` set to `t`. The `.tmp` file is deleted if the write fails.
- `(w-workspace-store-read FILE)` is wrapped in `condition-case`. On a parse error it renames the file to `FILE.bad`, returns `nil`, and shows a warning (FR-16).

Layout file format: the persp-mode save list for the one perspective, produced by `persp-save-to-file-by-names`. Written by this package, read by persp-mode's own loader after the savelist has been filtered (section 5.3).

### 3.3 `w-workspace-session.el` (persp-mode glue)

Covers FR-6 to FR-14, FR-10.

**Perspective identity.** Each perspective created by this package gets the persp parameter `w-workspace-root` (set with `set-persp-parameter`). The value is the folder key. A perspective without that parameter is a legacy one. For those, the folder is derived from its file buffers (section 3.5).

- `(w-workspace-session-find KEY)` returns the live perspective for a folder: the one whose root parameter, or derived root, matches the key.

**Switching.** `w-workspace-session-activate KEY` runs when the user picks a project:

1. If `find` returns a perspective, switch to it (FR-6). Stop.
2. Otherwise, if the layout file exists, read it, filter it (section 5.3), and load it with `persp-load-from-file-by-names`. Set the root parameter. Then switch (FR-7). Show the skipped-file count if any were skipped (FR-13).
3. Otherwise, create an empty perspective, set the root parameter, and run `projectile-find-file` in the folder (FR-8).

**Save filter.** The package adds one function at the front of `persp-save-buffer-functions`. It returns `'skip` for any buffer that is not a file buffer inside the project folder and not a dired buffer inside it. Otherwise it returns `nil`, which lets persp-mode's own functions handle the buffer as before. The filter reads the folder from a dynamic variable, `w-workspace-session--current-root`, bound while a layout is being saved. It never returns a `def-buffer` form, so persp-mode's logic is not replaced.

**Window restore fallback (FR-14, D7).** A window whose buffer was skipped is given the fallback buffer from D7 after the layout is loaded.

### 3.4 `w-workspace-merge.el` (duplicates)

Covers FR-17 to FR-21.

- `(w-workspace-merge-groups)` gets every perspective's folder (root parameter, or derived root). It groups them with `w-workspace-same-folder-p` and returns only the groups with two or more members.
- For each group, the plan is:
  - kept: the perspective with the most file buffers (D6);
  - removed: all others;
  - moves: the removed perspectives' buffers that the kept one does not already have;
  - dropped: the removed perspectives' window layouts.
- `w-workspace-merge-duplicates` shows the plans, asks once per group, and runs only on yes. Execution:
  1. `persp-add-buffer` for each move.
  2. Set the root parameter on the kept perspective.
  3. `persp-kill` each removed perspective with `DONT-KILL-BUFFERS` set to `t`. No buffer is closed (FR-19).
  4. Save the kept perspective's layout.
- FR-20: `w-workspace-session` shows a one-line message when `merge-groups` is not empty. The check runs when the `SPC l` list is shown. It reads live perspectives only, so it does not load any layout file, and it never merges.

### 3.5 Deriving a folder for a legacy perspective

Used by `find`, merge and FR-21:

1. Collect the file buffers of the perspective.
2. For each, take `projectile-project-root` of its directory. Resolve with `w-workspace-key`.
3. Pick the folder that most buffers fall under. On a tie, pick the shortest path.
4. If there are no file buffers, return `nil`. The perspective is then left alone.

### 3.6 `w-workspace.el` (entry point)

- `w-workspace-switch`: picks a label with `completing-read`, maps the label back to its key through the alist from `w-workspace-labels`, then runs `w-workspace-session-activate`. The label-to-key map must be built from the same list that is displayed, so every label maps to one key.
- `w-workspace-live-items`: returns `(label . key)` for live perspectives, deduplicated. The hydra uses this.
- `w-workspace-merge-duplicates`: entry point for `w-workspace-merge.el`.
- `w-workspace-save-all`: saves every perspective that has a folder. Used by the timer and by `kill-emacs-hook`.

## 4. Hooks and timers

| When | Hook or API | Action | Requirement |
|---|---|---|---|
| Leaving a perspective | `persp-before-switch-functions` | Save the current perspective, before the switch | FR-10 |
| Emacs exit | `kill-emacs-hook` | `w-workspace-save-all` | FR-10 |
| Every N minutes | `run-with-timer` (N from D4) | `w-workspace-save-all` | FR-10 |
| Any save | `persp-save-buffer-functions` (prepended) | Return `'skip` for buffers outside the layout | FR-11, FR-12 |
| Choosing a project | `w-workspace-switch` | Activate by folder key | FR-6 to FR-8 |

Apart from leaving a perspective, the timer and the exit save are the only writes that happen without the user taking an action.

## 5. Data and persistence

### 5.1 Perspective name

Perspectives created by this package are named by the folder key (the full real path). The name is only used as a lookup key internally. The UI shows the label from section 3.1, so the existing bare-name perspectives (like `keypay-dev`) keep working until they are merged or adopted.

### 5.2 Layout file

```
<persp-save-dir>/projects/keypay-dev-1a2b3c4d5e.eld
```

Contents: the persp-mode savelist for one perspective. The perspective's name inside the file is the folder key (section 5.1). The file name is derived from the folder (section 3.2), so no index file is needed.

### 5.3 Filtering a savelist on restore

Restore does not rely only on the save filter. Files written before this package existed can contain shell and magit placeholders. So on restore the savelist is filtered before it is loaded:

1. Read the savelist with `persp-savelist-from-savefile`.
2. Walk the tree. Keep a `def-buffer` entry only if it is a file inside the folder, or a dired buffer inside the folder.
3. Drop the rest. Count the file entries whose file no longer exists, and report the count (FR-13).
4. Load the filtered savelist with `persp-load-from-file-by-names`.

Reason: `persp-buffer-from-savelist` creates an empty buffer for any entry without a file, and for any file that is missing. Filtering first prevents that (FR-13).

## 6. Failure modes

| Failure | Behaviour |
|---|---|
| Layout file is corrupt | Rename to `.bad`, warn, open the project empty (FR-16) |
| Layout file names a deleted file | Skip it, count it, report the count (FR-13) |
| Project folder was deleted | Hidden from the list (FR-5). If called directly, show a message and do nothing |
| Emacs crashes mid-session | The layout is as of the last save. The timer (D4) limits the loss |
| Crash while writing a layout | Temp file plus rename: the old file survives (FR-15) |
| Two Emacs instances on one machine | Last save wins. Not handled in v1 |
| Two folders differing only by case, on a case-sensitive macOS volume | Treated as one folder. Rare; accepted trade-off for NFR-5 |
| Perspective with no file buffers and no root parameter | Left alone (FR-21) |

## 7. Testing

**Unit tests (ERT, no UI, `tests/elisp/w-workspace-test.el`)**

- Folder identity: trailing slash, symlink (create a temp dir and a link to it), case rule per platform.
- Labels: the three examples in the requirements, a list with no collisions, a collision that runs out of components.
- Duplicate grouping: a legacy perspective and a path-named perspective for one folder are one group.
- Save filter: file inside, file outside, dired inside, shell, magit, `*` buffer.
- Layout file name: same folder gives the same name; odd characters are replaced.
- Savelist filter: placeholders removed, missing files counted.

**Integration tests (ERT with persp-mode loaded in batch)**

- Create perspectives, save, kill them, load them again: the same file buffers and window count come back.
- Corrupt file: warning, `.bad` file, empty project.
- Merge: nothing moves when the answer is no. When the answer is yes, the kept perspective has the moved buffers and no buffer is killed.

**Manual**

- Acceptance checks A1 to A8 in `REQUIREMENTS.md` section 8.

## 8. Open technical checks (spike before coding)

These come from reading the persp-mode 3.0.9 source, and each one needs a quick test in a clean Emacs (`emacs -Q`) before the code depends on it.

| ID | Question | Why it matters |
|---|---|---|
| S1 | Does `persp-before-switch-functions` run before the switch, so `get-current-persp` is still the perspective being left? | Save-on-leave (FR-10). The source suggests yes |
| S2 | Does `persp-load-from-file-by-names` create the perspective, switch to it, or clash with an existing one? | Order of load and switch in 3.3 |
| S3 | What does a saved window configuration hold when its buffer was skipped by the filter? | Fallback in FR-14 and D7 |
| S4 | When the current perspective is killed with `persp-kill`, which one becomes current? | Merge step 3 |
| S5 | Does a `'skip` from `persp-save-buffer-functions` also drop the buffer from the saved window configuration? | Affects S3 |
| S6 | Which list does today's `SPC p p` use for its candidates? | `w-workspace-candidates` must match what the user sees now |

## 9. Integration with `config.org` (later step, not part of this design)

Listed here so the boundary is clear. Nothing in this list is done yet.

1. Load the package from `packages/w_workspace/`, the same way hydra is loaded (`config.org` around line 625).
2. Bind `SPC p p` to `w-workspace-switch`.
3. Set `persp-auto-save-opt` to `0` (D3). Keep `persp-auto-resume-time` at `-1`.
4. Make the `SPC l` hydra build its list from `w-workspace-live-items`. Keys `n` and `p` stay. The number keys switch by key, not by list position.
5. Remove the unused `w/ivy-persp-switch-project` helper (`config.org` around line 716). It is defined but not bound, and ivy is disabled.
6. The hydra file stays where it is.
