#!/usr/bin/env python3
"""grep must wait for a zg_query, and the gate must never trap a worker.

On local runs zg_query was used in 6 of 10 lookup runs although every brief mandates it; asking
in prose did not move that. The grep tool now declines its first ZG_FIRST_REFUSALS calls until a
zg_query has been made. With the gate, 10 of 10 runs used zg_query (7 refusals, each followed by
a zg_query), at no change in turns or correctness.

A gate that can strand a worker is worse than none, so most of this file is the ways it must
OPEN: after one zg_query whatever it returned, when zg is missing, when zg fails (any error text:
the CLI form and its codes have already changed once), after the refusal budget, and by switch.

Loaded from SOURCE with the decorator stripped, as test_ast_grep_tool.py does: importing needs the
`agents` package, which lives only in the openai-agents venv.
"""
import os, pathlib, sys, tempfile, types

BIN = pathlib.Path(__file__).resolve().parents[1] / "bin"
src = (BIN / "velo_oai_tools.py").read_text()

FAIL = 0
def check(desc, cond, extra=""):
    global FAIL
    print(f"  {'ok  ' if cond else 'FAIL'} {desc}{'' if cond else ' :: ' + str(extra)[:90]}")
    if not cond:
        FAIL += 1

_stub = types.ModuleType("agents")
_stub.function_tool = lambda f: f
sys.modules.setdefault("agents", _stub)

def load():
    m = types.ModuleType("plain")
    exec(compile(src.replace("@function_tool", ""), "velo_oai_tools", "exec"), m.__dict__)
    return m

def stubbed(zg_rc=0, zg_out="a.rs:1-2\nsymbol: f", zg_err="", zg_present=True):
    """A fresh module whose subprocess calls are faked: rg/grep find one line, zg answers as told."""
    m = load()
    calls = []
    def fake_run(cmd, timeout=120):
        calls.append(cmd[0])
        if os.path.basename(cmd[0]) == "zg":
            return zg_rc, zg_out, zg_err
        return 0, "src/x.rs:7:needle", ""
    m._run = fake_run
    # A real file stands in for the zg binary: the tool checks it exists, and patching
    # pathlib.Path.exists would leak into every later module this file builds.
    fake_zg = pathlib.Path(tempfile.mkdtemp()) / "zg"
    fake_zg.write_text("#!/bin/sh\n")
    m.shutil.which = lambda name: (str(fake_zg) if zg_present else "/nonexistent/zg") if name == "zg" else "/fake/" + name
    m.calls = calls
    return m

print("zg-first gate")

# Declines the first greps, then runs.
m = stubbed()
r1 = m.grep(pattern="needle")
r2 = m.grep(pattern="needle")
check("1st grep before any zg_query is declined", r1.startswith("NOT RUN") and "zg_query" in r1, r1)
check("2nd grep is declined", r2.startswith("NOT RUN"), r2)
check("a declined grep did not run the search", m.calls == [], m.calls)
r3 = m.grep(pattern="needle")
check("3rd grep runs: the budget is a nudge, never a deadlock", "needle" in r3, r3)

# One zg_query opens it.
m = stubbed()
m.zg_query(question="where is needle")
check("grep runs immediately after one zg_query", "needle" in m.grep(pattern="needle"))

# A zg_query that FOUND NOTHING still counts: the worker did ask.
m = stubbed(zg_out="")
m.zg_query(question="where is needle")
check("an empty zg answer still opens grep", "needle" in m.grep(pattern="needle"))

# Every way zg can be broken opens it, with no dependence on the error text.
m = stubbed(zg_rc=1, zg_err="Error: something this build has never said before")
m.zg_query(question="where is needle")
check("a failing zg opens grep whatever its error text", "needle" in m.grep(pattern="needle"))

m = stubbed(zg_present=False)
r = m.zg_query(question="where is needle")
check("a missing zg is reported", "not installed" in r, r)
check("a missing zg opens grep", "needle" in m.grep(pattern="needle"))

# The switch.
os.environ["VELO_ZG_FIRST"] = "0"
m = stubbed()
check("VELO_ZG_FIRST=0 turns the gate off", "needle" in m.grep(pattern="needle"))
del os.environ["VELO_ZG_FIRST"]

# Runs are independent: state belongs to one run.
m = stubbed()
m.grep(pattern="needle"); m.reset_run_state()
check("reset_run_state restores a fresh budget", m.grep(pattern="needle").startswith("NOT RUN"))

# Audit trail: the runner log records only result lengths, so a firing must be visible elsewhere.
log = pathlib.Path(tempfile.mkdtemp()) / "events.tsv"
os.environ["VELO_TOOL_EVENTS"] = str(log)
m = stubbed(); m.grep(pattern="needle")
del os.environ["VELO_TOOL_EVENTS"]
check("a refusal is appended to $VELO_TOOL_EVENTS", log.exists() and log.read_text().startswith("zg_first_refused\tneedle"))
m = stubbed(); m.grep(pattern="needle")
check("no events file is written when the variable is unset", not any(
    p.name == "events.tsv" and p.stat().st_size > 30 for p in log.parent.iterdir()))

print()
print("all zg-first gate checks passed" if FAIL == 0 else f"FAILURES: {FAIL}")
sys.exit(1 if FAIL else 0)
