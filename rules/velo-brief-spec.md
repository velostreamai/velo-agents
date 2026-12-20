# Velostream worker brief — required contents

Every brief handed to a delegated worker (`velo-deepseek`, `velo-haiku`,
`velo-glm`, `velo-local`) MUST contain the sections below. A brief missing any of them has
caused a real failed run; each rule here is paid for.

## 1. Target and isolation

- Absolute worktree path and branch name; state that both already exist and
  whether the worktree is clean or carries prior commits.
- "Do NOT `cd` into the worktree except for `gh` commands (gh has no `-C`)."
- Tell it to use `git -C`, `cargo --manifest-path`, and absolute paths.

## 2. Fresh line numbers

Compute every `file:line` anchor with `grep -n` AT DISPATCH TIME and say they
are freshly verified. Issue bodies go stale — #1835's `join.rs:130` had moved
to `:147`, and #1877's four sites had shifted. A worker that trusts a stale
anchor edits the wrong place or wastes turns hunting.

## 3. Pinned design — the worker never chooses

State the design decision as already made, in imperative form, and add:
"Do NOT choose an alternative approach. If you believe this design is wrong,
STOP and report why; do not substitute your own."

Where genuine options exist, that is an ORCHESTRATOR decision. Either pin one,
or make the task a read-only Stage-1 analysis that presents options and stops.

## 4. Blast-radius statement and size budget

Say how many call sites / files the change should touch, measured — not
guessed. Add a tripwire: "if you pass ~N files, STOP; you have taken the wrong
approach."

Measure across `src/`, `tests/` AND `examples/`. A grep of `src/` alone said
`process_stream_table_join` had one call site; the real count was 66, and the
worker burned every turn hand-editing before dying with nothing committed.

## 5. Explicit STOP conditions, and what success looks like

List what must halt the run. Critically, state when a RED gate is the CORRECT
outcome — otherwise a worker will manufacture a green one. A worker told only
"make it green" weakened a corpus gate and committed anyway.

If "fixed two files, four remain unsupported, gate red, stopping" is a
successful run, say so in those words.

## 6. SQL syntax — only for tasks that write or edit SQL

Velostream SQL is NOT Postgres, ksqlDB or Flink SQL. Name the references:

    docs/claude/SQL_GRAMMAR_RULES.md
    docs/sql/PARSER_GRAMMAR.md
    docs/sql/COPY_PASTE_EXAMPLES.md
    docs/user-guides/sql-annotations.md
    src/velostream/sql/CLAUDE.md

Reference idiom: `demo/trading/sql/ctas_file_trading.sql`,
`demo/trading/apps/*.sql`.

Require prove-before-use: grep the parser and grammar docs for any unfamiliar
function; absent means unsupported. Forbid inventing a construct to pass a
gate. Require complete statements — select list AND FROM clause, never a bare
fragment.

## 7. Validation commands, spelled out

Give the exact commands with `--manifest-path`. Include the gate:

    (cd <worktree> && ./run-commit.sh --fast)

State that it runs `cargo fmt` as a WET APPLY, and that anything it rewrites
MUST then be committed — the gate formats but cannot commit, and an
uncommitted reformat fails CI's independent `cargo fmt --check`. Two PRs in one
day shipped red for exactly this.

Forbid re-running the gate to get different output; tell it to read the log
path the script prints.

## 8. Authorization, stated explicitly

Say whether the worker may commit, push, open a PR, comment on issues. Never
leave it implied. Never authorize force-push, merge, or touching another
branch or worktree.

## 9. Test rules

- Name the existing test file to extend; only allow a new file if none fits,
  and then require registration in the parent `mod.rs`.
- "If any existing test goes red, do NOT delete, skip, `#[ignore]` or narrow
  it — STOP and report."
- Name the specific existing tests that must stay green as proof the change
  did not lose coverage.

## 10. Reporting

- Read the issue first (`gh issue view`), post a start comment, post a
  completion comment.
- Require the final report to state what was verified vs. assumed.
- Require `agent.log` in the worktree root with real UTC timestamps
  (`date -u +%FT%TZ`) and a `WHY:` line before each material change.

## 11. Known traps to restate in the brief

- Prior failed attempts: say what was tried and why it failed, so the worker
  does not repeat it.
- Prior findings from another worker: label them "verify, do not assume" — one
  worker's classification was wrong and would have propagated.
- Quoting: pass the brief via `--task "$(cat <file>)"`. Nested quotes have made
  models emit tool calls as plain text that never executed.


## 12. Incremental commits — so a timeout never loses work

A prompt timeout aborts the run. Any uncommitted edit is lost, and the task
restarts from zero. Two runs have died this way with work in the worktree.

Require in every implementation brief:

    Commit after each logical step, not once at the end. A timeout or crash
    must never lose completed work. Small commits are expected and will be
    squashed at merge; do NOT wait until everything is done and validated.
    If you are about to start a long step (a full gate run, a multi-file
    edit), commit what you already have FIRST.

Pair this with a generous `--prompt-timeout` (4h+ for implementation) rather
than relying on the default. Cost is unaffected — the timeout only bounds
wall-clock, not tokens.

## 13. Instruction style — ASD-STE100

Write every step in the style of ASD-STE100 (Simplified Technical English), the
aerospace standard for maintenance manuals. A weak model must find the action
without reading a story. A step that holds three actions gets one of them done.

Rules for a STEP (a numbered list item):

1. Write one action per step.
2. Start the step with the verb, in the imperative: "Run", "Edit", "Commit".
3. Use the active voice. Write "Run the gate", not "The gate should be run".
4. Keep the step to 20 words or fewer. An inline code span counts as one word.
5. Put a warning or STOP condition BEFORE the step it applies to.
6. Write the reason on its own line, under the step, as `Why: ...`.
7. Use each term with one meaning only. Use the terms in
   [`velo-glossary.md`](velo-glossary.md).

Descriptive text (context, prior failures, the design) can use sentences of up
to 25 words. It does not go in a step.

Bad:

    3. Run --fast, which formats in place, then check git status and commit any
       fmt changes since CI runs its own fmt --check.

Good:

    3. Run `(cd <worktree> && ./run-commit.sh --fast)`.
    4. Run `git -C <worktree> status`.
    5. Commit every file the gate reformatted.
       Why: the gate formats files but does not commit them. CI runs `cargo fmt --check`.

`velo-dispatch` and `velo-spec-review` run `velo_brief_ste_warn` on each brief.
It flags steps with more than 20 words, more than one sentence, or a chained
"then". It is ADVISORY: it warns and does not refuse. On its first run it
flagged 65 of the 140 steps in the 35 tracked briefs.

## 14. Pre-gate sweep — the tooling supplies it

Every brief carries [`worker-pre-gate-sweep.md`](worker-pre-gate-sweep.md) under a
`## PRE-GATE SWEEP` heading. It names the defect shapes that past gate rounds found one per round
(a second parser that diverges from the route's own, batch-constant work in a row loop, a route
nobody listed, ...) and the PR size cap. The worker sweeps for them before its first push and logs
one `CLASS-SWEEP` line per item.

Do not retype it. The lint refuses a brief without the heading. `velo-dispatch` appends the file to
a COPY of the brief when it is missing, under `~/.agents/state/dispatch/<issue>/`, and leaves your
file as it was. `velo-spec-review` attests the file as written, so there the section must already
be in the file: `cat ~/.agents/rules/worker-pre-gate-sweep.md >> <brief>`.

## Orchestrator's own obligations

- Verify results from `git log` / `git status` / the tests, never from the
  worker's self-report. Every silent failure found in one session was caught
  this way.
- Check `df -h` before a batch — worktree `target/` dirs are ~20 GB each and a
  full disk kills workers with errors that look like code bugs.
- Check the runner's final line for `changed=` and `leaked_tool_calls=`.
- Before dispatching a hot-path design (sql/execution, window_v2, processors, algorithms, readers), check it against sweep items 7 and 8: a per-batch clearing test, the exact per-row path only on failure, batch-constant work hoisted, and a 10/100-row bench with a stop threshold. Pin that shape in the brief; a per-row first draft costs a worker round.

## 15. Discovery and edit tooling — the brief SPECIFIES it (code-changing briefs)

A worker that is not told which query to run and which pattern to apply falls
back to `sed -n 'A,Bp'` slices and one-site-at-a-time edits. Measured on #2980
(DeepSeek, 266 tool calls, killed at the turn cap): about 82 line-range slices,
61 `grep -n`, 7 whole-file reads, ZERO `zg` and ZERO `ast-grep`. The policy text
in `velo-impl.md` did not change that, so the brief now carries the specifics.

A brief that changes code MUST contain a `## Discovery` section (heading outside
any fence) with BOTH parts:

0. **zg binds to the shell's cwd.** A dispatched worker (velo-dispatch) runs with cwd = its worktree, so bare `zg` is right. A NATIVE agent spawned with the Agent tool does NOT: its cwd is the orchestrator's, and a bare `zg` queries the wrong index (ZG.ENGINE.NOT_FOUND, then it falls back to grep). The brief for a native agent therefore writes every zg line through the wrapper `~/.agents/bin/velo-zg <worktree> "<question>"` (also `--callers <symbol>`, `--callees <symbol>`, `--rg -F "<literal>" src`), and the orchestrator builds the worktree's index with `zg --index --rebuild --graph` BEFORE spawning (`--graph` is what `--callers`/`--callees` need).
1. **Locate with `zg`.** One line per thing the worker must find, as the exact
   plain-English question to ask, in the CURRENT zg syntax (`zg "<question>"`,
   `zg --fts "<term>"`, `zg --rg -F "<literal>" <path>`; `zg query` and
   `zg index` no longer exist). Example: `zg "where the Iceberg source reader
   opens a table and reads the checkpoint"`. Name the files it is expected to
   return, so a wrong answer is visible.
2. **Edit with `ast-grep`.** For every structural change (rename, signature,
   field add, match arm, any pattern applied in 2+ sites or files) the pattern
   to dry-run, its expected match count, and the rewrite. Example:
   `ast-grep run --pattern 'SourceCheckpoint { $$$F }' --lang rust src/
   --json | jq length` expects 3, then the `--rewrite`. A brief whose
   change is single-site says so in one line ("no structural edit: Edit is
   fine"). Remember ast-grep is type-blind: name any symbol whose spelling
   collides across types.

The `velo-site-digest` the dispatcher injects (anchor bodies and a signature map)
is a head start, not a replacement: anything outside it is found with `zg`, never
with line-range slices. The brief also tells the worker to read a file whole in
one call and to batch independent searches into one turn.

What a brief still does NOT do: re-explain what `zg` or `ast-grep` are, or what
they cannot do. `velo-impl.md` owns that. The brief owns the SPECIFIC question and
the SPECIFIC pattern for this task.

An analysis-only brief (no code) is exempt, as it is from the validation commands:
it names the `zg` questions its findings will be grounded in.
