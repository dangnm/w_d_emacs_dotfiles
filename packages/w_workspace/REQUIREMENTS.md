# w-workspace: Requirements

**Status:** Draft for confirmation. No code written yet.
**Location:** `packages/w_workspace/`
**Depends on:** persp-mode and projectile (both already installed through Doom).

## 1. Problem

1. `SPC p p` picks a project, then always runs `projectile-find-file`, even when the project was already open. The layout the user left is lost.
2. A saved layout does not come back after a restart. persp-mode writes one autosave file for all projects on exit (`~/.config/emacs/.local/cache/layouts/autosave`). Nothing reads it back at startup, because `persp-auto-resume-time` is `-1`.
3. One folder can appear twice. The `SPC l` list shows two `keypay-dev` perspectives for the single folder `~/projects/keypay-dev`.

## 2. Goal

Choosing a project returns the user to where they left it, including after Emacs restarts. Each project folder appears once in every list.

## 3. Terms

- **Folder identity:** the folder's real path. Symlinks are resolved, the trailing slash is removed, and on macOS and Windows the comparison ignores case.
- **Project item:** one entry in a list. There is exactly one project item per folder identity.
- **Perspective:** the live persp-mode workspace for one project.
- **Layout:** the saved state of one project: its window layout and the buffers listed in FR-11.

## 4. Scope

**In v1**
- Choosing a project from `SPC p p`.
- Per-project layouts that survive restarts.
- A deduplicated list for `SPC p p` and for the `SPC l` hydra.
- A merge command for duplicate perspectives, run only after confirmation.

**Out of v1. Do not touch.**
- Shell buffers (`shell`, `eshell`, `vterm`) and magit buffers are not saved, not restored and not recreated. The package does not change how they behave.
- code-reader explanation and diagram panes are reopened on restore, from code-reader's saved explanation (FR-27). Nothing else in code-reader changes.
- Running processes are never saved.
- Recreating fresh shell or magit buffers on restore is a possible later version.

## 5. Functional requirements

### Lists and labels

- **FR-1** Each folder identity appears once in the `SPC p p` list and in the `SPC l` list, however many paths or perspectives point to it.
- **FR-2** Paths that resolve to the same folder are one item. This covers a trailing slash, a symlink, and case differences on macOS and Windows.
- **FR-3** Different folders are different items, even when they hold the same repo. Example: `~/projects/employment-hero` and `~/workspace/employment-hero` are two items with separate layouts.
- **FR-4** Labels show the folder name. When two items share a name, each of them gets its parent folder name added, and more parents if needed, until every label is unique:
  - `~/projects/keypay-dev` → `keypay-dev`
  - `~/projects/employment-hero` → `projects/employment-hero`
  - `~/workspace/employment-hero` → `workspace/employment-hero`
- **FR-5** Folders in projectile's known-projects list that no longer exist are hidden from the lists. They are not removed from projectile's list.

### Switching

- **FR-6** Choosing a project that already has a live perspective switches to it. No prompt, provided the layout holds a file or dired buffer of that folder (FR-26).
- **FR-7** Choosing a project with no live perspective but with a saved layout creates the perspective and restores the layout, provided the saved layout keeps a file of that folder. No prompt in that case.
- **FR-8** Choosing a project whose layout holds no file or dired buffer of its folder runs `projectile-find-file` in that folder, as a new project does. This covers a new project, a live layout with only another folder's files, and a saved layout whose files are gone.
- **FR-9** Restore is lazy. Nothing is loaded at Emacs startup.

### Saving and restoring

- **FR-10** A layout is saved when the user leaves a perspective, when Emacs exits, and on a timer (see D4).
- **FR-11** A layout contains:
  - the window layout;
  - file buffers whose file is inside the project folder;
  - dired buffers whose folder is inside the project folder.
- **FR-12** Everything else is left out, including the buffers listed in section 4.
- **FR-13** Restore never creates a blank placeholder buffer. A saved file that no longer exists is skipped, and the message area reports how many were skipped.
- **FR-14** A window whose buffer was skipped shows a fallback buffer, not a blank or broken one (see D7).
- **FR-15** A layout file is written to a temporary file first and then renamed over the old one. A crash mid-write cannot leave a half-written file.
- **FR-16** An unreadable layout file does not stop Emacs or the switch. The package shows a warning, opens the project empty, and renames the bad file with a `.bad` suffix.

### Merging duplicates

- **FR-17** Two perspectives that resolve to the same folder identity are duplicates.
- **FR-18** `w-workspace-merge-duplicates` lists each duplicate group. For each group it shows which perspective is kept, which is removed, how many buffers will move, and which window layout will be dropped. It acts only after a yes.
- **FR-19** A merge moves buffers into the kept perspective and then removes the other one. It never closes a buffer.
- **FR-20** When duplicates exist, the package shows a one-line message that suggests the merge command. It never merges by itself.
- **FR-21** A perspective with no folder in its name (for example the existing `keypay-dev`) is matched to a folder through its file buffers, not through its name. The folder must hold more than half of its file buffers. A perspective with no such folder is left alone.

### Integration

- **FR-22** `SPC p p` runs `w-workspace-switch`. `SPC l` keeps the hydra, and the hydra uses the same labels and project items.
- **FR-23** The package adds no keys under `SPC w`. Doom owns `SPC w r`.
- **FR-24** Project roots and the project list come from projectile (`projectile-project-root`, `projectile-known-projects`). The fallback for a new project is `projectile-find-file`.
- **FR-25** Layouts are stored under persp-mode's `persp-save-dir` (`cache/layouts/`), in a `projects/` subfolder. Each file name is built from the folder name plus a short hash of the folder identity.
- **FR-26** When a project's layout is shown, no window shows a file or dired buffer from another folder. Such a window is given the project's own buffer, or `*scratch*` if it has none. The foreign buffer is hidden, not killed or removed. Applies to `SPC p p` and to the `SPC l` list alike.
- **FR-27** A code-reader explanation and diagram that were on screen when a layout was saved are reopened on restore, from code-reader's saved explanation. Nothing is generated and Claude is not asked. A pane with no saved explanation is not reopened; its window shows `*scratch*`.

## 6. Non-functional requirements

- **NFR-1** Switching to a project with a saved layout feels immediate. Startup and list display do not read saved layouts.
- **NFR-2** Folder identity, labels and duplicate grouping are pure functions, so they can be tested without the UI.
- **NFR-3** Tests use ERT under `tests/elisp/`, in the same style as `packages/doom_code_reader/tests/elisp`.
- **NFR-4** The package needs nothing beyond persp-mode and projectile. It does not require hydra.
- **NFR-5** Works on macOS and Windows. The dotfiles target both (`INSTALL-WINDOWS.md`, `tangle-config.ps1`).
- **NFR-6** The package never edits projectile's known-projects file directly. It uses only projectile's own functions.

## 7. Decisions: confirm or change each default

| ID | Question | Default |
|---|---|---|
| D1 | A file from outside the project folder is open in the layout. Save it or skip it? | Skip |
| D2 | Include dired buffers in v1? | Yes |
| D3 | Turn off persp-mode's global autosave (`persp-auto-save-opt` set to 0), so per-project files are the only layout store? | Yes |
| D4 | Timer save for crash safety: how often? | Every 10 minutes |
| D5 | Labels: add parent folders only when names collide, or always? | Only on collision |
| D6 | Merge: which duplicate is kept? | The one with more file buffers |
| D7 | A window whose buffer was skipped shows what? | A file buffer from the same layout, else a dired buffer from it, else `*scratch*` |

Already confirmed: a project with no saved layout keeps find-file (FR-8). Separate folders for the same repo are separate items (FR-3).

## 8. Acceptance checks (manual)

- **A1** `SPC p p` on a project that is already open switches to it. No find-file prompt, provided the project already has a file open.
- **A10** In a project with a saved explanation, open the explanation and its diagram (the diagram above or below it). Quit Emacs, start it, press `SPC p p` on that project. The explanation and the diagram are back, above one another, and no Claude request is made.
- **A9** Open a file from project B while in project A (for example through dired). Switch to B and back to A. A's window shows no file from B. If A has no file of its own, the find-file prompt for A appears.
- **A2** Make two window splits in a project, switch away, switch back. The same splits are there.
- **A3** Restart Emacs, then `SPC p p` on that project. The layout is restored. No find-file prompt.
- **A4** `~/projects/x`, `~/projects/x/` and a symlink to it show as one item.
- **A5** `~/projects/employment-hero` and `~/workspace/employment-hero` show as two items labelled `projects/…` and `workspace/…`.
- **A6** A layout that had a shell and a magit buffer restores with no blank `*shell*` or `magit:` buffer.
- **A7** With an existing duplicate `keypay-dev`: the merge command shows the plan. Answering no moves nothing. Answering yes leaves one perspective, and no buffer is closed.
- **A8** A layout file corrupted by hand: Emacs starts, the project opens empty, and a `.bad` file is kept.
