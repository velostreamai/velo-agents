#!/usr/bin/env python3
"""What a tool RETURNED must reach the run log, safely, and gate events must land beside the log.

The log recorded `tool completed ... result_len=N` and nothing of the result, so a grep that found nothing and a file read of 40 KB
differed only in a number. And `$VELO_TOOL_EVENTS`, where the zg-first gate appends a refusal, was set by nothing, so every refusal was
dropped. These cases pin the two pure functions that fix both; the wiring lines are covered by reading them in the runner source.

Run:  .agents/tests/run.sh   (or: python3 .agents/tests/test_tool_result_log.py)
"""
from __future__ import annotations

import ast
import pathlib
import re

RUNNER = pathlib.Path(__file__).resolve().parent.parent / "bin" / "velo-openai-agents-runner.py"
SRC = RUNNER.read_text()
failures: list[str] = []


def check(label: str, got, want) -> None:
    if got == want:
        print(f"  PASS  {label}")
    else:
        print(f"  FAIL  {label}: got {got!r}, want {want!r}")
        failures.append(label)


tree = ast.parse(SRC)
wanted = {"summarise_tool_result", "tool_events_path"}
body = [n for n in tree.body
        if (isinstance(n, ast.FunctionDef) and n.name in wanted)
        or (isinstance(n, ast.Assign) and any(getattr(t, "id", "") == "SECRET_VALUE_RE" for t in n.targets))]
ns: dict = {"re": re}
exec(compile(ast.Module(body=body, type_ignores=[]), str(RUNNER), "exec"), ns)
result, events = ns["summarise_tool_result"], ns["tool_events_path"]

print("the result head")
check("a short result is kept whole", result("3 matches in src/lib.rs"), "3 matches in src/lib.rs")
check("newlines and runs of spaces collapse to one line", result("a\n\n  b\tc"), "a b c")
check("an empty result is visibly empty", result("   \n"), "")
long = result("x" * 500)
check("a long result is cut and says by how much", (len(long) < 260, "[+300 chars]" in long), (True, True))
check("a token is redacted", "ghp_" in result("token ghp_" + "A" * 20), False)
check("an sk- key is redacted", "sk-" in result("key sk-" + "b" * 20), False)

print("the events file")
check("it sits beside the run log", events("/tmp/run.log"), "/tmp/run.log.events")
check("no log file, no events file", events(None), None)

print("the wiring")
check("the runner sets VELO_TOOL_EVENTS from the log path",
      'os.environ.setdefault("VELO_TOOL_EVENTS", events)' in SRC, True)
check("on_tool_end logs the result head", "head={summarise_tool_result(body)!r}" in SRC, True)

print()
if failures:
    print(f"FAILED: {len(failures)} check(s): {', '.join(failures)}")
    raise SystemExit(1)
print("all tool-result logging checks passed")
