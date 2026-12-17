# Architecture: w_buffer_resize

This package adds two Doom Emacs commands that resize a row or column of windows by a ratio typed as digits:

- `SPC w , h` resizes the columns side by side with the current window (widths).
- `SPC w , v` resizes the rows stacked with the current window (heights).

The diagrams are in [ARCHITECTURE-DIAGRAM.md](ARCHITECTURE-DIAGRAM.md). This file explains how the parts fit and why they are split this way. For the feature's branch and review, see PR #17 (`w-buffer-resize-horizontal`).

---

## 1. What it does

- You type a ratio such as `1 2 1`. The windows in the chosen direction are sized in those proportions.
- A column or row can hold several windows. A stack of windows counts as one column, and all its windows get the same width. The same applies to rows of side-by-side windows.
- The command runs in the normal Emacs command loop. It reads digits with `read-event` and shows the typed ratio in the echo area. There is no minibuffer.

## 2. Goals and non-goals

**Goals**

- Resize from the keyboard in one short key sequence.
- Use the same rules for widths and heights.
- Keep the logic testable in batch Emacs, without a GUI.
- Keep `config.org` as wiring only. The logic stays in the package.

**Non-goals for now**

- Typing ratios with more than three digits. The cap is three keys, so 4-slot presets such as `1:2:2:1` cannot be typed.
- Saving, restoring or naming layouts.
- Resizing across frames, or changing the frame size.

## 3. Files

| File | Role |
| --- | --- |
| `packages/w_buffer_resize/w-buffer-resize.el` | Commands, key reader, slot lookup, size maths, resize application |
| `packages/w_buffer_resize/w-buffer-resize-test.el` | 27 ERT tests (pure functions, key reader, real windows in batch) |
| `config.org`, Windows binding section | Loads the package and binds `SPC w , h` and `SPC w , v` |
| `packages/w_buffer_resize/ARCHITECTURE.md` | This explanation |
| `packages/w_buffer_resize/ARCHITECTURE-DIAGRAM.md` | Diagrams for the same design |

## 4. The Emacs window model

Emacs arranges the windows of a frame as a tree.

- **Leaf windows** show a buffer. They are the things you see.
- **Internal windows** group other windows. A *horizontal* combination puts its children side by side. A *vertical* combination stacks them.

The package asks two questions of this tree:

- `window-combined-p WINDOW HORIZONTAL` says whether WINDOW's parent is a horizontal (`t`) or vertical (`nil`) combination.
- `window-parent`, `window-child` and `window-next-sibling` walk the tree.

Resizing an internal window resizes everything inside it. The package relies on this: a stack of four windows resizes as one column when one of its members is resized horizontally (checked in batch Emacs when the design was made).

Sizes are totals. `window-total-width` and `window-total-height` include mode lines and dividers, so the sizes of a combination's children add up to the size of the combination.

## 5. Slots: what the ratio applies to

A **slot** is one child of the nearest combination whose orientation matches the requested direction.

- For `horizontal`, slots are the columns side by side. Each one is a window or an internal window (a stack).
- For `vertical`, slots are the rows stacked. Each one is a window or an internal window (a side-by-side group).

`w-buffer-resize--slots` finds them. It starts at the selected window and climbs until it reaches a node whose parent has the requested orientation. The slots are that parent's children, in order.

Example: a left column of two windows (A on top, B below) beside one window C. The window tree is:

```
root (horizontal)
├── V (vertical)
│   ├── A
│   └── B
└── C
```

| Selected | Direction | Climb stops at | Slots |
| --- | --- | --- | --- |
| A or B | horizontal | V | `[V, C]`: two columns |
| A or B | vertical | A or B | `[A, B]`: two rows |
| C | horizontal | C | `[V, C]`: two columns |
| C | vertical | none (root has no vertical parent) | nil, so "Nothing to resize" |

This is why the screenshot case works. Before the change, the lookup only started from a window whose parent was horizontal, so a window inside the left column found nothing.

## 6. Command flow

1. `w-buffer-resize-horizontal` or `w-buffer-resize-vertical` calls `w-buffer-resize--run` with its direction.
2. `--run` finds the slots around the selected window. If there are fewer than two, it reports "Nothing to resize" and reads no keys.
3. `--read-digits` reads keys until Enter, a third digit, or a cancel key.
4. A cancel key reports "Resize cancelled" and stops here.
5. `--fit` makes the digit list match the number of slots: missing digits become 1, extra digits are dropped.
6. `--apply` computes the target sizes and resizes every slot except the last.
7. The echo area reports the ratio used, for example `Resized to 1:2:1`.

## 7. Key reading

`w-buffer-resize--read-digits` is a loop over `read-event`:

- Digits `1` to `4` are added to the list. Other digits (`0`, `5` to `9`) and other keys are ignored.
- The third digit ends input straight away. The cap is `w-buffer-resize-max-keys`, which is 3.
- Enter (`RET`, `C-j` or the `return` event) ends input. Enter with no digits gives an empty list, which `--fit` turns into all 1s, so the slots get equal sizes.
- Esc, `C-g`, or no event at all cancels.
- The reader stops at the third digit and does not consume the event after it. The test `third-digit-applies-without-enter` checks this, so a following Enter is left for Emacs.

## 8. Ratio to sizes

`--sizes ratio total` splits `total` in proportion to the ratio. Each size is rounded to a whole number, and the last size takes the rounding remainder, so the sizes add up to `total`.

With a total of 100:

| Ratio | Sizes |
| --- | --- |
| 1 1 | 50 50 |
| 1 3 | 25 75 |
| 1 2 1 | 25 50 25 |
| 2 1 1 | 50 25 25 |
| 4 1 | 80 20 |

## 9. Applying the sizes

`--apply slots ratio direction` works from the first slot to the last:

- For each slot except the last, it works out the change needed: target size minus current size.
- It calls `window-resize` on that slot with that change. The last argument is `t` for horizontal and `nil` for vertical.
- The last slot is never resized directly. It takes what is left, so the total stays the same.

If Emacs refuses a resize, for example because a window would go below its minimum size, the sizes end up different from the ratio. The total still matches the parent's size.

## 10. Wiring in config.org

The Windows binding block of `config.org` does four things:

1. Sets `w-buffer-resize-path` from `w-dotfiles-folder-path`.
2. Adds that path to `load-path`.
3. Requires `w-buffer-resize` with the `NOERROR` argument set, so a missing package does not stop the rest of the config.
4. Binds `SPC w , h` and `SPC w , v` with `map!` under the leader. The prefix `SPC w ,` also holds the existing `m` binding (toggle maximized buffer).

`config.org` is tangled into Doom's `config.el`. On Windows this is done by `tangle-config.ps1`.

## 11. Testing

Run from the repo root:

```
emacs -Q --batch -L packages/w_buffer_resize \
  -l packages/w_buffer_resize/w-buffer-resize-test.el \
  -f ert-run-tests-batch-and-exit
```

The tests fall into three groups:

- **Pure functions**: fitting digits, size maths, and the key reader driven by `unread-command-events`.
- **Real windows**: layouts are built with `split-window-right` and `split-window-below`, then the slot lookup, `--apply`, and the commands are checked against the real window sizes. The batch frame is only 80 by 25, so the stack helper calls `balance-windows` before each split and lowers `window-min-height` while building the layout.
- **Vertical and horizontal**: each direction has its own layouts, including a side-by-side pair counted as one row.

The tests do not show what appears on screen, and they do not exercise Evil or Doom key handling, GUI frames, or fixed-size windows. Those need a manual check in Emacs.

## 12. Known limits and open choices

- **Three-key cap.** Four-slot presets cannot be typed. Raising the cap changes the rule that the third digit applies straight away.
- **Minimum sizes.** Emacs' `window-min-width` and `window-min-height` can stop a resize early. The total is kept, but the ratio may not be exact.
- **Silent ignores.** Keys other than the allowed digits and Enter, Esc or `C-g` do nothing and give no message.
- **Not checked.** `window-size-fixed`, side windows, and tab bars have not been tested with this command.

## 13. Extending

- **A new direction** (for example diagonal) would need a new slot lookup and a new key. `--run` takes the direction, so the rest of the flow can stay as it is.
- **Presets** could sit on top of the same path. A preset would just pass its ratio to `--apply`.
- **A higher cap** only changes `w-buffer-resize-max-keys` and the tests that depend on it. The UI rule about when the third digit applies would need a decision first.
