# Architecture diagrams: w_buffer_resize

Diagrams for [ARCHITECTURE.md](ARCHITECTURE.md). The text there explains each part. These pictures show how they connect.

## 1. Components

How `config.org`, the package, Emacs and the tests fit together.

```mermaid
flowchart LR
  subgraph CFG["config.org (Windows binding)"]
    LOAD["load-path and require (NOERROR)"]
    MAP["map! SPC w , h and SPC w , v"]
  end
  subgraph PKG["packages/w_buffer_resize/w-buffer-resize.el"]
    HCMD["w-buffer-resize-horizontal"]
    VCMD["w-buffer-resize-vertical"]
    RUN["--run direction"]
    SLOTS["--slots window direction"]
    READ["--read-digits"]
    FIT["--fit digits count"]
    SIZES["--sizes ratio total"]
    APPLY["--apply slots ratio direction"]
  end
  subgraph EMACS["Emacs window and input API"]
    TREE["window-combined-p, window-parent,<br/>window-child, window-next-sibling"]
    SIZE["window-total-width, window-total-height,<br/>window-resize"]
    KEYS["read-event and message"]
  end
  TESTS["w-buffer-resize-test.el<br/>27 ERT tests"]

  LOAD --> PKG
  MAP --> HCMD
  MAP --> VCMD
  HCMD --> RUN
  VCMD --> RUN
  RUN --> SLOTS
  RUN --> READ
  RUN --> FIT
  RUN --> APPLY
  APPLY --> SIZES
  SLOTS --> TREE
  APPLY --> SIZE
  READ --> KEYS
  TESTS -.-> SLOTS
  TESTS -.-> READ
  TESTS -.-> SIZES
  TESTS -.-> APPLY
```

## 2. Command flow

What happens after `SPC w , h` or `SPC w , v`.

```mermaid
flowchart TD
  START(["SPC w , h or SPC w , v"]) --> CMD["command calls --run with its direction"]
  CMD --> FIND["--slots: find the slots around the selected window"]
  FIND --> COUNT{"fewer than 2 slots?"}
  COUNT -- yes --> NONE["message: Nothing to resize"]
  COUNT -- no --> READ["--read-digits: read keys"]
  READ --> CANCEL{"cancelled?"}
  CANCEL -- yes --> CANC["message: Resize cancelled"]
  CANCEL -- no --> FIT["--fit: pad with 1s or drop extras"]
  FIT --> APPLY["--apply: resize every slot except the last"]
  APPLY --> DONE["message: Resized to 1:2:1"]
```

## 3. Window tree and slot lookup

The layout from the screenshot: a left column of two windows (A above B) beside one window C.

```mermaid
flowchart TD
  ROOT["root: horizontal combination"] --> V["V: vertical combination"]
  ROOT --> C["window C (diagram)"]
  V --> A["window A (top)"]
  V --> B["window B (bottom)"]
```

What `--slots` returns for each starting window:

| Starting window | Direction | Climbs to | Slots returned |
| --- | --- | --- | --- |
| A or B | horizontal | V (V's parent is horizontal) | `[V, C]`, two columns |
| A or B | vertical | A or B (their parent V is vertical) | `[A, B]`, two rows |
| C | horizontal | C (its parent is horizontal) | `[V, C]`, two columns |
| C | vertical | no match, the search reaches the root | nil, so "Nothing to resize" |

## 4. Interaction sequence

Who talks to whom, from the key press to the message.

```mermaid
sequenceDiagram
  actor User
  participant Leader as Doom leader map
  participant Cmd as w-buffer-resize-horizontal
  participant Run as --run
  participant Win as Emacs windows
  User->>Leader: SPC w , h
  Leader->>Cmd: call command
  Cmd->>Run: direction horizontal
  Run->>Win: --slots of the selected window
  Win-->>Run: slots, left to right
  alt fewer than 2 slots
    Run-->>User: Nothing to resize
  else 2 or more slots
    loop until Enter, a third digit, or a cancel key
      Run-->>User: echo Resize ratio with typed digits
      User->>Run: digit 1 to 4, or an ignored key
    end
    Run->>Run: --fit digits to the slot count
    Run->>Win: window-resize every slot except the last
    Run-->>User: Resized to 1:2:1
  end
```

## 5. Key reader states

The states of `--read-digits`.

```mermaid
stateDiagram-v2
  [*] --> Reading
  Reading --> Reading: digit 1 to 4, fewer than 3 typed
  Reading --> Reading: other key, ignored
  Reading --> Applied: third digit
  Reading --> Applied: Enter (no digits gives equal sizes)
  Reading --> Cancelled: Esc, C-g or no event
  Applied --> [*]
  Cancelled --> [*]
```

## 6. Ratio to sizes

Each ratio becomes sizes that add up to the total (the example uses a total of 100). The last size takes the rounding remainder.

```mermaid
flowchart LR
  R1["1 2 1"] --> S1["25 50 25"]
  R2["1 3"] --> S2["25 75"]
  R3["2 1 1"] --> S3["50 25 25"]
  R4["4 1"] --> S4["80 20"]
```
