# Setting up environment variables for Code Reader

Code Reader reads its model settings and API keys from environment variables.
This guide says which variables exist, where to keep them, how to load them on
each platform, and how to check that Emacs can see them.

## 1. The variables

| Variable | What it is for | Secret | Example value |
|---|---|---|---|
| `DOOM_CODE_READER_MODEL` | The model used when `code-reader-model` is `nil` | no | `litellm/gemini/gemini-3.1-flash-lite` |
| `DOOM_CODE_READER_MODEL_KEY` | The key of the provider named in the model (`anthropic/`, `openai/`, `gemini/`) | **yes** | your provider key |
| `LITELLM_API_KEY` | The key of the LiteLLM proxy (for `litellm/…` models) | **yes** | your LiteLLM key |
| `LITELLM_BASE_URL` | The address of the LiteLLM proxy (the same address the company scripts use before `/models`) | no | `https://…` (from your company's setup) |
| `DOOM_CODE_READER_FOLDERS` | Extra folders the reader may read, separated by `:` | no | `$HOME/code:$HOME/notes` |

**A model that goes through LiteLLM must start with `litellm/`.** Put the prefix in
front of the model name your proxy knows. For example:

```sh
export DOOM_CODE_READER_MODEL="litellm/openai/gpt-6-sol"
```

Without the prefix, `openai/gpt-6-sol` goes straight to OpenAI, and Code Reader asks
for `DOOM_CODE_READER_MODEL_KEY` instead of `LITELLM_API_KEY`. The same goes for
`gemini/…` and `anthropic/…`. Only the `litellm/` prefix sends the request to your
proxy.

You do **not** need these for Code Reader:

- `ANTHROPIC_API_KEY`, `OPENAI_API_KEY`, `GEMINI_API_KEY`. Code Reader's model
  API path never reads them. Use `DOOM_CODE_READER_MODEL_KEY` instead, with the
  same value if you like. The Claude CLI path removes `ANTHROPIC_API_KEY` by
  default (`code-reader-claude-env-remove`).

## 2. Which value wins, and what is linked to what

- The model comes from the first of these that is set: the Emacs setting
  `code-reader-model`, then `DOOM_CODE_READER_MODEL`, then the Claude CLI's default.
- Keys have no fallbacks, and each key goes only to its own address:
  - `DOOM_CODE_READER_MODEL_KEY` is sent only to `anthropic/`, `openai/` and `gemini/` models.
  - `LITELLM_API_KEY` is sent only to `litellm/` models, at `LITELLM_BASE_URL`.
- The engine reads the variables when it starts. Changing them has no effect
  until the engine restarts (see section 7).

## 3. Keep the values in one private file

Put the values in one file outside the repository:

```sh
# ~/.config/doom-code-reader/env.sh
# Private: keep permissions at 600, and never commit this file.
# A model that goes through LiteLLM must start with litellm/ (section 1).
export DOOM_CODE_READER_MODEL="litellm/gemini/gemini-3.1-flash-lite"
export LITELLM_BASE_URL="<address from your company's LiteLLM setup>"
export LITELLM_API_KEY="<your LiteLLM key>"
# Only if you call a provider directly (for example gemini/… without LiteLLM):
# export DOOM_CODE_READER_MODEL_KEY="<your provider key>"
export DOOM_CODE_READER_FOLDERS="$HOME/code"
```

Then restrict the file and create its folder:

```sh
mkdir -p ~/.config/doom-code-reader
chmod 700 ~/.config/doom-code-reader
chmod 600 ~/.config/doom-code-reader/env.sh
```

Rules for this file:

- Keep it out of every git repository. The dotfiles do not ignore it, so do not
  create it inside the repository.
- Never write keys into `.org`, `.el`, `.md` or any other tracked file, into
  commit messages, or into pull request descriptions.
- Do not paste the output of `env`, `printenv`, `set` or `(getenv …)` for a key
  into a chat, an issue or a screenshot. Those commands print the key.

## 4. Load the file on each platform

The file is loaded by the shell, so Emacs gets the values only if Emacs is
started from a shell that loaded them. Pick the section for your platform.

### 4.1 macOS: Emacs started from a terminal

Add this line to `~/.zshenv`. Every zsh reads that file, including the ones
that start a terminal or run `emacs` from one:

```sh
[ -r "$HOME/.config/doom-code-reader/env.sh" ] && . "$HOME/.config/doom-code-reader/env.sh"
```

Open a new terminal, then start Emacs from it:

```sh
emacs                                   # or: /Applications/Emacs.app/Contents/MacOS/Emacs
```

If you run an Emacs daemon, start the daemon from that terminal too, and restart
the daemon after any change:

```sh
emacs --daemon
emacsclient -c
```

### 4.2 macOS: Emacs started from the Dock, Spotlight or `open`

These start Emacs without your shell, so `~/.zshenv` is **not** read. The
variables are then missing inside Emacs, and Code Reader reports for example
"set DOOM_CODE_READER_MODEL_KEY" even though you set it.

This setup (the dotfiles) does not copy shell variables into Emacs, and does not
use the `exec-path-from-shell` package. So for a Dock or Spotlight start, you
need one of these:

1. Start Emacs from a terminal, as in section 4.1. This is the simplest option.
2. Use `exec-path-from-shell`. It runs your login shell at startup and copies
   the variables you name into Emacs. To set it up in Doom, add
   `(package! exec-path-from-shell)` to `packages.el`. Then, in `config.el`,
   enable it on macOS and name the five variables from section 1. The package's
   README shows the variable that takes the list of names; its name has changed
   between versions, so check it there. The package is not installed in this
   setup yet, so this option is not tested. Confirm it with section 6 after a
   restart.

### 4.3 Linux

Use the same file. Load it from `~/.profile` (login shells) or `~/.zshenv`, and
start Emacs from a terminal, as in section 4.1. Desktop launchers may not read
these files, so use the approach from section 4.2. This has not been tested on
this machine.

### 4.4 Android (Termux)

Emacs and the engine both run inside Termux. The engine listens on a Unix
socket that only Termux programs can reach.

Add this line to `~/.bashrc`:

```sh
[ -r "$HOME/.config/doom-code-reader/env.sh" ] && . "$HOME/.config/doom-code-reader/env.sh"
```

Then open a new Termux session and start Emacs from it. To read folders on
shared storage, run `termux-setup-storage` once. It creates `~/storage/shared`,
which you can list in `DOOM_CODE_READER_FOLDERS`, for example
`$HOME/storage/shared/Projects`. This has not been tested on a device yet.

## 5. Install the Python packages

The engine runs with the Python named in `code-reader-python-command`, which
defaults to `python3`. The model API needs these packages in that Python:

| Package | Needed for | Version |
|---|---|---|
| `jsonschema` | Always | 4.26 or newer |
| `openai` | `openai/…` and `litellm/…` models | 3.66 or newer |
| `anthropic` | `anthropic/…` models | 2.18 or newer |
| `google-genai` | `gemini/…` models (direct Gemini; not needed for `litellm/gemini/…`) | 3.8 or newer |

Install only the rows you use. With LiteLLM, `jsonschema` and `openai` are enough.
The Claude CLI path needs none of them. The `pip install` lines in the README use
the system Python, which fails on Homebrew Python. Use the steps below instead.

### 5.1 Check whether the packages are already there

```sh
python3 -c "import jsonschema, openai; print('packages present')" || echo "packages missing"
```

This checks the `python3` of your terminal. The engine uses the Python that Emacs
picks, so check that too: press `M-:` and evaluate `(code-reader-transport-python)`.

### 5.2 macOS (Homebrew Python): use a virtual environment

Homebrew's Python refuses `pip install` into its own folders, with a message that
contains `externally-managed-environment`. Do not add `--break-system-packages`.
Create a virtual environment for the engine instead:

```sh
python3 -m venv ~/.local/share/doom-code-reader/venv
~/.local/share/doom-code-reader/venv/bin/python -m pip install "jsonschema>=4.26" "openai>=3.66"
```

If you use Anthropic or Gemini directly, add `"anthropic>=2.18"` or
`"google-genai>=3.8"` to the last line. Check the result:

```sh
~/.local/share/doom-code-reader/venv/bin/python -c "import jsonschema, openai; print('packages present')"
```

Code Reader finds this environment by itself. While `code-reader-python-command`
is still its default, `python3`, the engine uses
`~/.local/share/doom-code-reader/venv/bin/python` whenever that file exists. You do
not need to change any setting.

Restart Emacs from a terminal, or run `M-x code-reader-shutdown-engine`, so that the
engine starts again with the new behaviour.

If you keep the packages somewhere else, set `code-reader-python-command` to that
Python instead. Run `M-x customize-variable`, enter the setting, give the full path
(run `echo $HOME` to see your home folder), and choose "Save for future sessions".
Code Reader then uses your setting, not the default venv.

### 5.3 Termux (Android)

The same steps work in Termux. Use `python` instead of `python3` if `python3`
is not found:

```sh
python -m venv ~/.local/share/doom-code-reader/venv
~/.local/share/doom-code-reader/venv/bin/python -m pip install "jsonschema>=4.26" "openai>=3.66"
```

`openai` depends on `pydantic`, which has parts written in Rust. If the install
stops with a compiler or Rust error, run `pkg install rust`, then run the `pip
install` line again. Set `code-reader-python-command` to the full path of the
venv's `python`, as in 5.2. This has not been tested on a device yet.

### 5.4 After you change the packages

Run `M-x code-reader-shutdown-engine`. The engine loads its packages when it
starts. If an answer still reports a missing package, check that
the engine uses the venv path. Press `M-:` and evaluate `(code-reader-transport-python)`,
which shows the Python the engine starts with (section 5.2).

## 6. Check the setup

### In the shell

This prints whether each variable is set, without printing its value:

```sh
for name in DOOM_CODE_READER_MODEL DOOM_CODE_READER_MODEL_KEY LITELLM_API_KEY LITELLM_BASE_URL DOOM_CODE_READER_FOLDERS; do
  eval "value=\${$name-}"
  if [ -n "$value" ]; then echo "$name: set"; else echo "$name: not set"; fi
done
```

### In Emacs

Press `M-:` (`eval-expression`) and type each expression. The first one shows
the model name, which is not secret. The second shows only `t` or `nil`:

```elisp
(getenv "DOOM_CODE_READER_MODEL")
(and (getenv "DOOM_CODE_READER_MODEL_KEY") t)
(and (getenv "LITELLM_API_KEY") t)
```

Do not evaluate `(getenv "…KEY")` on its own, because the echo area shows the key.

### In Code Reader

Ask a short question about a small file. If a variable is missing, the message
says which one, for example "set DOOM_CODE_READER_MODEL_KEY to the API key for
gemini". If the answer appears, the setup works.

## 7. When the change takes effect

The engine reads the variables only when it starts, and it stops by itself after
30 minutes with no open reader. After you change `env.sh` or `~/.zshenv`:

1. Quit Emacs, or stop the daemon (`emacsclient -e '(kill-emacs)'`), then start
   it again from a terminal that has loaded the new values (section 4).
2. Or, in a running Emacs whose own environment is already correct, run
   `M-x code-reader-shutdown-engine`. The next request starts a new engine.

`code-reader-shutdown-engine` does not change Emacs's own environment. If Emacs
itself lacks a variable, as in section 4.2, the shutdown command does not help.

## 8. Problems and fixes

| What you see | Cause | Fix |
|---|---|---|
| "set DOOM_CODE_READER_MODEL_KEY" but you exported it | Emacs was started without your shell (Dock, Spotlight) | Section 4.2. Check with `(getenv …)` in Emacs |
| You changed the file, and nothing changed | The engine is still running with the old values | Section 7 |
| "unknown provider 'x'" | The model name has a typo, or no provider prefix | Use `anthropic/`, `openai/`, `gemini/` or `litellm/`, then the model name |
| "set LITELLM_BASE_URL" | The proxy address is missing | Set `LITELLM_BASE_URL` (section 1) |
| "set LITELLM_API_KEY" | The proxy key is missing | Set `LITELLM_API_KEY` |
| "set DOOM_CODE_READER_MODEL_KEY" while you use LiteLLM | The model name is missing the `litellm/` prefix | Put `litellm/` in front, for example `litellm/openai/gpt-6-sol` (section 1) |
| You set only `ANTHROPIC_API_KEY`, and the message says the key is missing | Code Reader's API path ignores it | Set `DOOM_CODE_READER_MODEL_KEY` to the same key |
| "the anthropic package is not installed", "the API backend needs jsonschema" (or openai, google-genai) | The package is not installed in the Python that `code-reader-python-command` names | Section 5: install into the virtual environment, then point `code-reader-python-command` at it |

## 9. Keep the secrets safe

- Keep keys only in `env.sh` (section 3), with permissions 600.
- Your `~/.zshenv` already has several tokens written in plain text, including
  `ANTHROPIC_API_KEY`. The file is not in git, but it is readable by every user on
  this Mac (`-rw-r--r--`). Set `chmod 600 ~/.zshenv`, and move those values into a
  private file of their own, as in section 3, if you want them kept apart.
- If a key was ever pasted into a chat, a file in the repository, or a log, rotate
  it with your provider, then update `env.sh`.
- To remove a key, delete its line from `env.sh`, then restart the engine (section 7).
