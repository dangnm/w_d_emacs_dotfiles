#!/usr/bin/env python3
"""Stand-in for the Claude Code CLI, used by tests. Makes no network calls.

It reproduces the parts of the real CLI that the engine depends on:

* ``--version`` and ``--help`` (the help text lists every flag the engine needs).
* stream-json output with the same event shapes as Claude Code 2.1.330.
* Session semantics, enabled when ``FAKE_CLAUDE_STATE`` names a JSON file:
  ``--session-id X`` fails with "already in use" if X exists;
  ``--resume X`` fails with "No conversation found" if X is unknown.

Behaviour is chosen with ``FAKE_CLAUDE_MODE``:

* ``ok`` (default): structured explanation covering the requested target lines.
* ``sleep``: prints the init event, then sleeps ``FAKE_CLAUDE_SLEEP`` seconds.
* ``not_json``: result text is not JSON and there is no structured output.
* ``bad_range``: one valid section plus one that points past the end of the file.
* ``is_error``: the result reports an API error.
* ``no_result``: exits 1 with stderr only.
* ``echo_argv``: like ``ok`` but writes the argv to ``FAKE_CLAUDE_ARGV_LOG``.
* ``detail_skip``: a detail explanation leaves out the first code line of each call.
* ``detail_bad``: a detail explanation has no ``lines`` list.
* ``diagram``: a follow-up answer has one valid Mermaid diagram, inside a code fence.
* ``diagram_bad``: a follow-up answer has one diagram that is not Mermaid.
* ``diagram_many``: a follow-up answer has four valid diagrams (only three are kept).
* ``links``: a follow-up answer has a diagram with three code links, of which one is right.
* ``flow_retry``: a question under the Changed files list breaks a flow rule until it is asked again.
* ``flow_never``: a question under the Changed files list breaks a flow rule every time.
* ``summary_empty``: a summary has no question and no answer.
"""

from __future__ import annotations

import json
import os
import re
import sys
import time
import uuid

REQUIRED_HELP_FLAGS = (
    "--print", "--output-format", "--verbose", "--include-partial-messages", "--json-schema",
    "--tools", "--allowedTools", "--disallowedTools", "--permission-mode", "--permission-prompts",
    "--restricted", "--max-budget-usd", "--session-id", "--resume", "--append-system-prompt", "--model",
    "--effort",
)


def _arg_value(argv: list[str], flag: str) -> str | None:
    if flag in argv:
        index = argv.index(flag)
        if index + 1 < len(argv):
            return argv[index + 1]
    return None


def _emit(obj: dict) -> None:
    sys.stdout.write(json.dumps(obj, ensure_ascii=False) + "\n")
    sys.stdout.flush()


def _load_state(path: str | None) -> set[str] | None:
    if not path:
        return None
    try:
        with open(path, encoding="utf-8") as handle:
            return set(json.load(handle))
    except FileNotFoundError:
        return set()


def _save_state(path: str, known: set[str]) -> None:
    with open(path, "w", encoding="utf-8") as handle:
        json.dump(sorted(known), handle)


def _detail_structured(prompt: str, mode: str) -> dict:
    """Explain each code line of the target, as the detail prompt asks, from the numbered snapshot."""
    if mode == "detail_bad":
        return {"notes": ["no lines list"]}
    match = re.search(r"Target lines:\s*(\d+)-(\d+)", prompt)
    start, end = (int(match.group(1)), int(match.group(2))) if match else (1, 1)
    code = {int(number): text for number, text in re.findall(r"^\s*(\d+)\| (.*)$", prompt, re.MULTILINE)}
    lines = []
    skipped = False
    for number in range(start, end + 1):
        if not code.get(number, "").strip():
            continue
        if mode == "detail_skip" and not skipped:
            skipped = True
            continue
        lines.append({"line": number, "explanation": f"Giải thích dòng {number}."})
    return {"lines": lines}


_FAKE_DIAGRAM = (
    "sequenceDiagram\n"
    "    participant Caller\n"
    "    participant Service\n"
    "    Caller->>Service: checkoutUrl()\n"
    "    Service-->>Caller: url\n"
)


_FAKE_LINKED_DIAGRAM = (
    "sequenceDiagram\n"
    "    participant Caller as [1] Caller\n"
    "    participant Service\n"
    "    Caller->>Service: [2] checkoutUrl()\n"
    "    Service-->>Caller: [3] url\n"
)


def _answer_structured(mode: str) -> dict:
    answer = {"answer": "Đây là câu trả lời giả lập cho câu hỏi."}
    if mode == "diagram":
        answer["diagrams"] = [{
            "name": "checkout url",
            "title": "Sequence diagram of [checkoutUrl]",
            "mermaid": "```mermaid\n" + _FAKE_DIAGRAM + "```",
            "links": [],
        }]
    elif mode == "diagram_bad":
        answer["diagrams"] = [{"name": "bad", "title": "Not Mermaid", "mermaid": "Caller -> Service",
                               "links": []}]
    elif mode == "diagram_many":
        answer["diagrams"] = [
            {"name": f"part {number}", "title": f"Part {number}", "mermaid": _FAKE_DIAGRAM, "links": []}
            for number in range(1, 5)
        ]
    elif mode == "links":
        # The first link is right. The second names a symbol that is not on its line, and the
        # third points outside the project. Only the first is stored.
        answer["diagrams"] = [{
            "name": "checkout flow",
            "title": "Calls from Caller to Service",
            "mermaid": _FAKE_LINKED_DIAGRAM,
            "links": [
                {"element": "Caller", "file": "lisp/sample.el", "line": 1, "symbol": "greet", "number": 1},
                {"element": "checkoutUrl()", "file": "lisp/sample.el", "line": 5, "symbol": "greet",
                 "number": 2},
                {"element": "Service", "file": "../outside.el", "line": 1, "symbol": "greet", "number": 3},
            ],
        }]
    else:
        answer["diagrams"] = []
    return answer


# A question under the Changed files list draws the flow of the change. Its diagram follows the flow
# rules: a sequence diagram with messages, or a flowchart whose arrows carry step numbers, and it links
# the changed file. The flowchart without step numbers breaks them.
_CHANGED_FLOW = (
    "sequenceDiagram\n"
    "    participant Caller as [1] sample.el\n"
    "    participant Service\n"
    "    Caller->>Service: checkoutUrl()\n"
    "    Service-->>Caller: url\n"
)
_CHANGED_FLOW_LINKS = [{"element": "Caller", "file": "lisp/sample.el", "line": 1, "symbol": "", "number": 1}]
_UNNUMBERED_FLOW = 'flowchart LR\n    A["[1] sample.el"] --> B["Service"]\n'
_UNNUMBERED_FLOW_LINKS = [{"element": "A", "file": "lisp/sample.el", "line": 1, "symbol": "", "number": 1}]
# The arrow out of a screen names its button in quotes. ui_ok names a button the project holds, and
# ui_unknown one it does not.
_UI_FLOW_LABEL = {
    "ui_ok": '1. Starts the payment setup (button "Automated payment")',
    "ui_unknown": '1. Starts the payment setup (button "Nonexistent button")',
}
_SCREEN_LINKS = [{"element": "A", "file": "lisp/sample.el", "line": 1, "symbol": "", "number": 1}]


def _changed_structured(mode: str, prompt: str) -> dict:
    """Answer a question under the Changed files list.

    ``flow_retry`` breaks a flow rule until the prompt says which rule it broke, and ``flow_never``
    breaks one every time.
    """
    answer = {"answer": "Đây là câu trả lời giả lập cho câu hỏi."}
    if mode == "diagram":
        answer["diagrams"] = [{"name": "checkout url", "title": "Sequence diagram of [checkoutUrl]",
                               "mermaid": _CHANGED_FLOW, "links": _CHANGED_FLOW_LINKS}]
    elif mode == "diagram_many":
        answer["diagrams"] = [
            {"name": f"part {number}", "title": f"Part {number}", "mermaid": _CHANGED_FLOW,
             "links": _CHANGED_FLOW_LINKS}
            for number in range(1, 5)
        ]
    elif mode == "changed_links":
        # A changed file is linked by its path at a line that is not its first, with no symbol. A
        # second box names a file the branch did not change: its link is dropped, and its number.
        answer["diagrams"] = [{
            "name": "changed flow",
            "title": "How the changed files link",
            "mermaid": 'flowchart LR\n    A["[1] sample.el"] -->|"1. Calls"| B["[2] elsewhere.el"]\n',
            "links": [
                {"element": "A", "file": "lisp/sample.el", "line": 5, "symbol": "", "number": 1},
                {"element": "B", "file": "lisp/elsewhere.el", "line": 1, "symbol": "", "number": 2},
            ],
        }]
    elif mode in ("ui_gap", "ui_ok", "ui_unknown"):
        # ui_gap names no button until the answer is asked again, because the prompt then names the rule it broke.
        if mode == "ui_gap":
            label = _UI_FLOW_LABEL["ui_ok"] if "names no button" in prompt else "1. Starts the payment setup"
        else:
            label = _UI_FLOW_LABEL[mode]
        answer["diagrams"] = [{
            "name": "payment start", "title": "How the payment starts",
            "mermaid": f'flowchart LR\n    D["ProcessPayments.tsx"] -->|"{label}"| A["[1] sample.el"]\n',
            "links": _SCREEN_LINKS,
        }]
    elif mode in ("flow_retry", "flow_never"):
        fixed = mode == "flow_retry" and "did not follow the rules for its diagram" in prompt
        answer["diagrams"] = [{
            "name": "checkout url", "title": "Sequence diagram of [checkoutUrl]",
            "mermaid": _CHANGED_FLOW if fixed else _UNNUMBERED_FLOW,
            "links": _CHANGED_FLOW_LINKS if fixed else _UNNUMBERED_FLOW_LINKS,
        }]
    else:
        answer["diagrams"] = []
    return answer


_CARRIED_MODIFIED = (
    "sequenceDiagram\n"
    "    participant Caller as sample.el\n"
    "    participant Service as [2] Service\n"
    "    Caller->>Service: checkoutUrl()\n"
)

_FAKE_MODIFIED_DIAGRAM = (
    "sequenceDiagram\n"
    "    participant Caller as [1] Caller\n"
    "    participant Service\n"
    "    Caller->>Service: [2] checkoutUrl()\n"
    "    Service-->>Caller: [3] url\n"
    "    Caller->>Service: [4] retry()\n"
)


def _modify_structured(mode: str, prompt: str) -> dict:
    if mode == "modify_none":
        return {"answer": "Nothing in the code calls for a change.", "diagrams": []}
    if mode == "flow_never":
        # A change to a flow that leaves the arrow without its step number, every time.
        return {
            "answer": "Added a retry.",
            "diagrams": [{
                "name": "ignored", "title": "Flow with a retry", "mermaid": _UNNUMBERED_FLOW,
                "links": [{"element": "A", "file": "lisp/sample.el", "line": 1, "symbol": "greet", "number": 1}],
            }],
        }
    if mode == "modify_carry":
        # The Caller box keeps its label, and has no link of its own: its link is carried over.
        return {
            "answer": "Renamed the caller.",
            "diagrams": [{
                "name": "ignored", "title": "Flow", "mermaid": _CARRIED_MODIFIED,
                "links": [{"element": "Service", "file": "lisp/sample.el", "line": 1, "symbol": "greet", "number": 2}],
            }],
        }
    if mode == "modify_gap":
        # The Config box names a file and has no link, until the answer is asked again.
        linked = "did not follow the rules for its diagram" in prompt
        links = [{"element": "Caller", "file": "lisp/sample.el", "line": 1, "symbol": "greet", "number": 1}]
        mermaid = ("sequenceDiagram\n    participant Caller as [1] Caller\n"
                   f"    participant Config as {'[2] sample.el' if linked else 'sample.el'}\n"
                   "    Caller->>Config: load()\n")
        if linked:
            links.append({"element": "Config", "file": "lisp/sample.el", "line": 1, "symbol": "greet", "number": 2})
        return {"answer": "Added a load.",
                "diagrams": [{"name": "ignored", "title": "Flow", "mermaid": mermaid, "links": links}]}
    if mode in ("modify_ui_gap", "modify_ui_unknown"):
        # The screen box is linked to its file. Its arrow names no button until the answer is asked again,
        # and modify_ui_unknown names a button the project does not hold, every time.
        if mode == "modify_ui_unknown":
            label = _UI_FLOW_LABEL["ui_unknown"]
        elif "names no button" in prompt:
            label = _UI_FLOW_LABEL["ui_ok"]
        else:
            label = "1. Starts the payment setup"
        return {
            "answer": "Added the payment start.",
            "diagrams": [{
                "name": "ignored", "title": "Flow",
                "mermaid": f'flowchart LR\n    D["[2] ProcessPayments.tsx"] -->|"{label}"| A["[1] sample.el"]\n',
                "links": [
                    {"element": "D", "file": "ui/ProcessPayments.tsx", "line": 1,
                     "symbol": "ProcessPayments", "number": 2},
                    {"element": "A", "file": "lisp/sample.el", "line": 1, "symbol": "greet", "number": 1},
                ],
            }],
        }
    if mode == "modify_bad_link":
        # The Service link names a symbol that is not on its line, so the engine does not keep it.
        return {
            "answer": "Added a call.",
            "diagrams": [{
                "name": "ignored", "title": "Flow",
                "mermaid": ("sequenceDiagram\n    participant Caller as [1] Caller\n"
                            "    participant Service as [2] Service\n    Caller->>Service: run()\n"),
                "links": [
                    {"element": "Caller", "file": "lisp/sample.el", "line": 1, "symbol": "greet", "number": 1},
                    {"element": "Service", "file": "lisp/sample.el", "line": 1, "symbol": "nosuchsymbol", "number": 2},
                ],
            }],
        }
    return {
        "answer": "Added a retry from Caller to Service.",
        "diagrams": [{
            "name": "ignored",
            "title": "Flow with a retry",
            "mermaid": _FAKE_MODIFIED_DIAGRAM,
            "links": [
                {"element": "Caller", "file": "lisp/sample.el", "line": 1, "symbol": "greet", "number": 1},
                {"element": "retry()", "file": "lisp/sample.el", "line": 1, "symbol": "greet", "number": 4},
            ],
        }],
    }


def _summary_structured(prompt: str, mode: str) -> dict:
    """A summary of the questions in the prompt: its question names how many were summarised, so a test can check it."""
    if mode == "summary_empty":
        return {"question": "", "answer": ""}
    count = len(re.findall(r"^Question \d+: ", prompt, re.MULTILINE))
    return {"question": f"Tóm tắt {count} câu hỏi", "answer": f"Tóm tắt giả lập cho {count} câu hỏi."}


def _structured(prompt: str, mode: str) -> dict:
    if "Task: write one question and one answer that replace" in prompt:
        return _summary_structured(prompt, mode)
    if "Task: change a diagram" in prompt:
        return _modify_structured(mode, prompt)
    if "Task: answer a question about one diagram" in prompt:
        return {"answer": "The checkout service calls it.", "diagrams": []}
    if "Detail task:" in prompt:
        return _detail_structured(prompt, mode)
    if "Section refresh:" in prompt:
        return {"explanation": "Giải thích làm mới giả lập cho đoạn này."}
    if "Question from the reader" in prompt:
        if "Files the branch changed" in prompt:
            return _changed_structured(mode, prompt)
        return _answer_structured(mode)
    match = re.search(r"Target lines:\s*(\d+)-(\d+)", prompt)
    start, end = (int(match.group(1)), int(match.group(2))) if match else (1, 1)
    sections = [
        {
            "source_start": start,
            "source_end": end,
            "title": "Đoạn giải thích",
            "explanation": "Đây là giải thích giả lập cho các dòng được chọn.",
        }
    ]
    if mode == "bad_range":
        sections.append(
            {"source_start": 9000, "source_end": 9001, "title": "Sai vị trí", "explanation": "lỗi"}
        )
    return {
        "summary": "Tóm tắt giả lập.",
        "sections": sections,
        "dependencies": ["không có"],
        "data_flow": [],
        "notes": ["Đây là đầu ra của fake_claude."],
    }


def main() -> int:
    argv = sys.argv[1:]
    if argv == ["--version"]:
        print("2.1.330 (Claude Code)")
        return 0
    if argv == ["--help"]:
        print("Usage: claude [options]\n\nOptions:\n" + "\n".join(f"  {flag}" for flag in REQUIRED_HELP_FLAGS))
        return 0

    mode = os.environ.get("FAKE_CLAUDE_MODE", "ok")
    state_path = os.environ.get("FAKE_CLAUDE_STATE")
    log_path = os.environ.get("FAKE_CLAUDE_ARGV_LOG")
    if log_path:
        with open(log_path, "a", encoding="utf-8") as handle:
            handle.write(json.dumps(argv) + "\n")

    prompt = sys.stdin.read()
    session_id = _arg_value(argv, "--session-id") or _arg_value(argv, "--resume") or str(uuid.uuid4())
    resuming = "--resume" in argv

    known = _load_state(state_path)
    if known is not None:
        if resuming and session_id not in known:
            sys.stderr.write(f"No conversation found with session ID: {session_id}\n")
            _emit({"type": "result", "subtype": "error_during_execution", "is_error": True,
                   "session_id": session_id, "result": "", "num_turns": 0})
            return 1
        if not resuming and session_id in known:
            sys.stderr.write(f"Error: Session ID {session_id} is already in use.\n")
            return 1
        known.add(session_id)
        _save_state(state_path, known)

    if mode == "no_result":
        sys.stderr.write("boom: simulated failure\n")
        return 1

    _emit({"type": "system", "subtype": "init", "session_id": session_id, "model": "claude-test-model",
           "tools": ["Glob", "Grep", "Read"], "apiKeySource": "none"})

    if mode == "sleep":
        time.sleep(float(os.environ.get("FAKE_CLAUDE_SLEEP", "30")))

    if mode == "is_error":
        _emit({"type": "assistant", "is_api_error_message": True, "api_error_status": 400,
               "api_error_type": "invalid_request_error", "session_id": session_id,
               "message": {"content": [{"type": "text", "text": "Credit balance is too low"}]}})
        _emit({"type": "result", "subtype": "success", "is_error": True, "session_id": session_id,
               "result": "Credit balance is too low", "total_cost_usd": 0, "num_turns": 1,
               "api_error_status": 400})
        return 0

    if mode == "not_json":
        text = "Đây không phải JSON."
        _emit({"type": "stream_event", "event": {"type": "content_block_delta", "index": 0,
                                                  "delta": {"type": "text_delta", "text": text}}})
        _emit({"type": "result", "subtype": "success", "is_error": False, "session_id": session_id,
               "result": text, "total_cost_usd": 0.001, "num_turns": 1, "duration_ms": 12})
        return 0

    structured = _structured(prompt, mode)
    payload = json.dumps(structured, ensure_ascii=False)
    for index in range(0, len(payload), 40):
        _emit({"type": "stream_event", "event": {"type": "content_block_delta", "index": 0,
                                                  "delta": {"type": "input_json_delta",
                                                            "partial_json": payload[index:index + 40]}}})
    _emit({"type": "result", "subtype": "success", "is_error": False, "session_id": session_id,
           "result": "", "structured_output": structured, "total_cost_usd": 0.0011, "num_turns": 1,
           "duration_ms": 25})
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
