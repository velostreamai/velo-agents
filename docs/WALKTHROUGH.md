# Walkthrough — driving one issue from label to merge

This follows one ticket through the factory. Output marked **captured** was
produced by running the command against the Velostream repo (issue #3214, PR #3209).
Everything else is what the step does, taken from the [README](../README.md);
run it yourself to see your own output.

The rule that runs through every step: **`velo-dispatch` is the only way to launch
a worker, nothing merges by hand, and a result is verified from `git`, never from
the worker's own report.**

## 0. Check the backend

```bash
velo-local status        # which local backend is up (llama-server is the default)
```

Only matters for `worker:local`. Skip it for `worker:deepseek` or `worker:codex`.

## 1. Route the ticket with a label

Routing is a label, nothing else. Pick the cheapest worker that can do the job:

| Label | Use for |
|---|---|
| `worker:local` | free, scoped implementation and audits, slower |
| `worker:free` | free OpenRouter tier, low-risk scoped work |
| `worker:deepseek` | very cheap, fast, scoped work against a **pinned** design |
| `worker:haiku` | cheap Claude leg |
| `worker:glm` | pricier, multi-step reasoning |
| `worker:codex` | most expensive, architecture-weight work where a wrong answer costs more than the run |

```bash
gh issue edit 3214 --add-label worker:deepseek
```

## 2. Write the brief, then dry-run it

A brief names the files, the symbols to anchor on (not line numbers), the exact test
shape, and the decisions already made. Exploratory briefs for cheap workers fail.
The brief contract is in [`rules/velo-brief-spec.md`](../rules/velo-brief-spec.md).

`--dry-run` runs every check and launches nothing. Always run it first.

**Captured — a dispatch refused, because the issue has no worker label:**

```
$ velo-dispatch 3214 brief.md --dry-run
── validating #3214 ─────────────────────────────────
  ok open: spike: adopt Apache DataSketches (datasketches crate) for mergeable APPROX_COUNT_DISTINCT and approximate percentiles
  ok no blocking labels

NOT READY: #3214 has no 'worker:*' label — routing is undefined.
    Add one of:
      worker:free      ...
      worker:local     free, local Qwen3-Coder. Scoped impl + audits, slower.
      worker:deepseek  very cheap. Fast scoped impl against a PINNED design.
      ...
```

`NOT READY` is the refusal. Fix what it names and run `--dry-run` again until it
passes. Each check exists because a real run was wasted without it (stale anchors,
a "one call site" that was 66, a gate weakened to look green, a run that lost its
work to a timeout).

## 3. Dispatch and wait

```bash
velo-dispatch 3214 brief.md --wait
```

Launch it with `run_in_background: true` from Claude Code. A hook denies the call
without `--wait`, so a finished dispatch cannot go unnoticed. The dispatch prepares
a worktree off current `origin/master`, assigns the issue, and starts the worker
named by the label.

## 4. Watch, then verify from git

```bash
velo-status -v           # every worker in one call
```

Each row shows state, commits on the branch, dirty files, the agent log's size and
age, and the branch. A worker that reports success but shows **0 commits** and a clean
tree did nothing. Check `git -C <worktree> log` and run the tests; do not take
the report's word.

## 5. Gate the PR

```bash
velo-pr-gate 3209 --plan
```

**Captured:**

```
#3209  ci: iceberg lane on the Mac PR gate, shared scripts for both workflows
  files: 6 (src=0 tests=1)
  gates needed:
    - code-review  (independent reviewer)

would dispatch:
  code-review  -> codex review (needs the brief's ATTACK section filled in)
  second-opinion -> velo-local, same brief, non-blocking
```

The plan reads the diff and says which gates it needs. A PR touching `src/` also
gets `check-code` and `check-spec`. Write a scope file (what the PR changes, plus an
`## ATTACK` section saying what the reviewer should try to break), then run one round:

```bash
velo-gate-run 3209 scope.md        # run in the background
```

`velo-pr-gate` refuses without a scope file and refuses an empty diff range, because
reviewing no diff returns a vacuous approve.

## 6. Record the verdict

```bash
velo-gate-finish 3209 <sha> --pass <check-code-report> <code-review-report>
# or --block, if the review found something that must change
```

This posts each report stamped `gate: <name> @ <sha>` and then sets the label
(`gate:passed` / `gate:blocked`). A gate result is valid only for the commit it ran
against.

If a planned leg did not run, it is never counted as a pass. Skipping one is a named
person's decision, recorded as
`--waive <gate>='<reason>' --approved-by '<who>'`.

## 7. Merge

```bash
velo-merge 3209
```

It refuses unless the PR is `gate:passed` **at the current head sha** and CI is green.
If you push after the gate, the sha moves and the gate is stale; run the gates again.
`velo-gate-sweep <pr> [...]` shows head sha against gated sha for several PRs at once
and marks a stale one `STALE`.

## When something goes wrong

| You see | Meaning | Do |
|---|---|---|
| `NOT READY: ...` from `velo-dispatch` | a pre-flight check failed | fix what it names, `--dry-run` again |
| worker `done`, 0 commits, clean tree | it did nothing | read the agent log; re-brief, do not re-run blindly |
| `STALE` in `velo-gate-sweep` | the head moved after the gate ran | run the gates again at the new head |
| `velo-merge` refuses | not `gate:passed` at head, or CI red | check `gh pr checks`, re-gate |
| run stopped part-way | work may be on the branch | `--resume` (README, "Resuming a run that stopped") |

For the reasoning behind each gate, the full flag lists and the troubleshooting
section, see the [README](../README.md).
