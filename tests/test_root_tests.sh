#!/bin/bash
# test_root_tests.sh — velo-root-tests, and the velo-gate-run hook that runs it before a gate launches (D1).
#
# ./run-commit.sh --fast runs the lib and unit tests and `--test mod`, not the root tests/*.rs targets. PR 3317 changed
# code one of them exercises, passed every gate, and failed CI on that target. What is pinned here, each behaviour with
# a mutant copy that goes RED when it is removed:
#
#   A  which root targets are selected (velo-root-tests --list):
#      A1  a changed src/ file's stem selects the targets that mention it
#      A2  whole words only: declared_columns_extra is not declared_columns
#      A3  a target that mentions nothing relevant is not selected
#      A4  a fn/struct/enum the diff ADDS is a name a target can mention
#      A5  a fn/struct/enum the diff REMOVES is a name too
#      A6  a rename still counts the old name (--no-renames)
#      A7  a mod.rs's directory is a name (src/sql/mod.rs -> sql)
#      A8  a root target the PR itself changed is always selected
#      A9  tests/mod.rs is never a target (`--test mod` already runs it)
#      A10 only the root: tests/sub/*.rs is not a target
#      A11 --list selects and prints, and runs nothing
#      A12 at most 40 names are matched, and a note says so
#      A13 nothing selected: one line, exit 0, nothing run
#   R  the selected targets run one at a time, all of them; PASS/FAIL per target; exit 1 when any FAILs
#   B  refusals exit 2: no worktree, a third argument, an unknown flag, a directory that is no worktree, a base-ref
#      that is not in the repository
#   H  velo-gate-run refuses the round when a root target fails or the check cannot run; the check runs in the PR's
#      worktree against origin/<default>; VELO_SKIP_ROOT_TESTS=1 skips it and says so; a transient gh failure on the
#      head branch is retried, as velo-pr-gate's own reads are
#
# Fixtures: a throwaway git repository with base, feature, capacity and no-match branches; a `cargo` stub on PATH that
# logs its --test argument and fails the targets named in $CARGO_FAIL; a `gh` stub that answers the head branch; a fake
# velo-pr-gate and velo-task, as test_gate_run_task.sh has them. No network, no real cargo.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/test-timeouts.sh"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BIN="$(cd "$HERE/.." && pwd)/bin"
ROOT_REAL="$BIN/velo-root-tests"
RUN_REAL="$BIN/velo-gate-run"
PREAMBLE_REAL="$(cd "$HERE/.." && pwd)/rules/gate-attack-preamble.md"
FAILED=0
ok()   { printf '  ok   %s\n' "$1"; }
fail() { printf '  FAIL %s\n' "$1"; FAILED=1; }

[[ -x "$ROOT_REAL" ]] || { fail "velo-root-tests not found or not executable at $ROOT_REAL"; exit 1; }
[[ -x "$RUN_REAL" ]] || { fail "velo-gate-run not found or not executable at $RUN_REAL"; exit 1; }
[[ -s "$PREAMBLE_REAL" ]] || { fail "the shipped preamble is missing or empty: $PREAMBLE_REAL"; exit 1; }

TMPD=$(mktemp -d)
trap 'rm -rf "$TMPD"' EXIT
FX="$TMPD/fx"
TPR=4711
SCOPE="$TMPD/scope.md"
mkdir -p "$TMPD/bin" "$TMPD/rules" "$TMPD/mut"
cp "$PREAMBLE_REAL" "$TMPD/rules/gate-attack-preamble.md"
# A caller's repo or hook setting must not leak into the fixture: the default repo, and no skip unless a scenario sets it.
unset VELO_REPO VELO_GATE_REPO VELO_SKIP_ROOT_TESTS
export PATH="$TMPD/bin:$PATH"
export VELO_STATE="$TMPD/state"
export VELO_SECOND_OPINION=0
export VELO_CHECK_CODE=sonnet
export VELO_ROOT_TESTS_BIN="$ROOT_REAL"
export CARGO_LOG="$TMPD/cargo.log"
export CARGO_FAIL="$TMPD/cargo-fail"
export GH_FAIL_ONCE="$TMPD/gh-fail-once"
GATE_CALLS="$TMPD/gate-calls.log"; export GATE_CALLS
TASK_CALLS="$TMPD/task-calls.log"; export TASK_CALLS
TASK_VERDICTS="$TMPD/task-verdicts"; export TASK_VERDICTS
ROOT_UNDER_TEST="$ROOT_REAL"
RUN_UNDER_TEST="$RUN_REAL"

# ── stubs on PATH ───────────────────────────────────────────────────────────────
cat > "$TMPD/bin/cargo" <<'EOF'
#!/bin/bash
# Stub for `cargo nextest run --manifest-path M --no-default-features --test T`: logs the call, and fails
# T when it is named in $CARGO_FAIL (one name per line).
printf '%s\n' "$*" >> "$CARGO_LOG"
t=""; prev=""
for a in "$@"; do
  if [[ "$prev" == --test ]]; then t="$a"; fi
  prev="$a"
done
if [[ -n "$t" && -s "$CARGO_FAIL" ]] && grep -qxF -- "$t" "$CARGO_FAIL"; then
  echo "stub: $t FAILED (named in CARGO_FAIL)"
  exit 1
fi
echo "stub: $t passed"
EOF
chmod +x "$TMPD/bin/cargo"

cat > "$TMPD/bin/gh" <<'EOF'
#!/bin/bash
# Stub: velo-gate-run asks only for the PR's head branch.
case "$*" in
  *headRefName*)
    if [[ -e "$GH_FAIL_ONCE" ]]; then rm -f "$GH_FAIL_ONCE"; echo "gh stub: a transient failure" >&2; exit 1; fi
    echo "feature/root" ;;
  *) echo "gh stub: unexpected call: $*" >&2; exit 1 ;;
esac
EOF
chmod +x "$TMPD/bin/gh"

# Fake velo-pr-gate: just enough of the three steps the wrapper walks to reach the run step.
cat > "$TMPD/bin/velo-pr-gate" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$GATE_CALLS"
PRN="$1"; shift
GD="$VELO_STATE/gate/$PRN"; mkdir -p "$GD"
mode=run
for a in "$@"; do
  case "$a" in
    --plan)       mode=plan ;;
    --brief-only) mode=brief ;;
  esac
done
case "$mode" in
  plan)
    printf '#%s fake pr\n  gates needed:\n    - code-review  (independent reviewer)\n' "$PRN" ;;
  brief)
    cat > "$GD/review-brief.md" <<BRIEF
READ-ONLY review of the PR.

## ATTACK

<<< FILL THIS IN — what is worth this reviewer's effort. >>>

## Also confirm

- nothing
BRIEF
    printf '  ok --brief-only: brief ready at %s\n' "$GD/review-brief.md" ;;
  run)
    printf 'gate run: %s --exec --wait\n' "$PRN"
    printf '%s\n' a1b2c3d > "$GD/gated.sha"
    printf 'codex\n' > "$GD/review.log"
    printf '**Verdict:** approve | approve-with-findings | blocked\n' >> "$GD/review.log"
    ( : ) & p=$!; wait "$p"
    printf '%s\n' "$p" > "$GD/review.log.pid"
    printf 'GATE-RUN-OUTPUT-MARKER\n' ;;
esac
EOF
chmod +x "$TMPD/bin/velo-pr-gate"

# Fake velo-task: `run` executes the job here and now and records its verdict; `status` prints `<id> <verdict>`.
cat > "$TMPD/bin/velo-task" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$TASK_CALLS"
case "$1" in
  run)
    id="$2"; shift 2
    while [[ $# -gt 0 && "$1" != "--" ]]; do shift; done
    if [[ $# -gt 0 ]]; then shift; fi
    "$@"; rc=$?
    if [[ $rc -eq 0 ]]; then v=ok; else v="failed($rc)"; fi
    mkdir -p "$TASK_VERDICTS"
    printf '%s\n' "$v" > "$TASK_VERDICTS/$id"
    printf '%s\n' "$id"
    ;;
  status)
    id="${2:-}"
    v=$(cat "$TASK_VERDICTS/$id" 2>/dev/null)
    printf '%s %s\n' "$id" "${v:-in-flight}"
    ;;
esac
EOF
chmod +x "$TMPD/bin/velo-task"

# ── the fixture repository ──────────────────────────────────────────────────────
commit_all() {   # <message>
  git -C "$FX" add -A || { echo "fixture: git add failed" >&2; exit 1; }
  git -C "$FX" -c commit.gpgsign=false commit -q -m "$1" || { echo "fixture: commit '$1' failed" >&2; exit 1; }
}
use_branch() {   # <branch>
  git -C "$FX" checkout -q "$1" || { echo "fixture: checkout of $1 failed" >&2; exit 1; }
}

make_fixture() {   # the base: origin/master, a Cargo.toml and the root targets the scenarios select or refuse
  rm -rf "$FX"; mkdir -p "$FX/src/lib" "$FX/src/sql" "$FX/tests/sub"
  git -C "$FX" init -q || { echo "fixture: git init failed" >&2; exit 1; }
  git -C "$FX" config user.email fixture@example.invalid
  git -C "$FX" config user.name fixture
  git -C "$FX" symbolic-ref HEAD refs/heads/base
  printf '[package]\nname = "fixture"\nversion = "0.0.0"\n' > "$FX/Cargo.toml"
  printf 'pub fn declared_columns() -> usize { 1 }\n' > "$FX/src/lib/declared_columns.rs"
  printf 'pub fn retired_helper() {}\n' > "$FX/src/lib/other.rs"
  printf 'pub fn old_module_fn() -> u8 { 7 }\n' > "$FX/src/lib/old_module.rs"
  printf 'pub mod stuff;\n' > "$FX/src/sql/mod.rs"
  printf '// declared_columns: the umbrella\nmod sub;\n' > "$FX/tests/mod.rs"
  printf 'use fixture::declared_columns;\n#[test]\nfn stem() {}\n' > "$FX/tests/root_stem.rs"
  printf '// declared_columns_extra is a different word\n#[test]\nfn superword() {}\n' > "$FX/tests/root_super.rs"
  printf '#[test]\nfn plain() {}\n' > "$FX/tests/root_plain.rs"
  printf 'use fixture::declared_columns;\n#[test]\nfn nested() {}\n' > "$FX/tests/sub/nested.rs"
  printf '// retired_helper is mentioned here\n#[test]\nfn removed() {}\n' > "$FX/tests/root_removed.rs"
  printf '// brand_new_helper is mentioned here\n#[test]\nfn added() {}\n' > "$FX/tests/root_added.rs"
  printf '// old_module is mentioned here\n#[test]\nfn renamed() {}\n' > "$FX/tests/root_renamed.rs"
  printf '// the sql layer is mentioned here\n#[test]\nfn dir() {}\n' > "$FX/tests/root_dir.rs"
  printf '#[test]\nfn changed() {}\n' > "$FX/tests/root_changed.rs"
  printf '// name_045 is the one past the cap\n#[test]\nfn capped() {}\n' > "$FX/tests/root_cap.rs"
  printf '# fixture\n' > "$FX/README.md"
  commit_all base
  git -C "$FX" update-ref refs/remotes/origin/master HEAD || { echo "fixture: update-ref failed" >&2; exit 1; }
}

make_feature() {   # the PR under test: a body change, an add, a removal, a rename, a src/sql change, two root-file changes
  git -C "$FX" checkout -q -B feature/root refs/remotes/origin/master || { echo "fixture: checkout feature/root failed" >&2; exit 1; }
  printf 'pub fn declared_columns() -> usize { 2 }\n' > "$FX/src/lib/declared_columns.rs"
  printf 'pub fn brand_new_helper() {}\n' > "$FX/src/lib/other.rs"
  git -C "$FX" mv src/lib/old_module.rs src/lib/new_module.rs || { echo "fixture: git mv failed" >&2; exit 1; }
  printf '// touched in this PR\n' >> "$FX/src/sql/mod.rs"
  printf '// declared_columns: the umbrella, touched\nmod sub;\n' > "$FX/tests/mod.rs"
  printf '#[test]\nfn changed() { assert!(true); }\n' > "$FX/tests/root_changed.rs"
  commit_all feature
}

make_capfeat() {   # 45 new fns in one file: the cap is 40, so name_045 (in root_cap.rs) is past it
  local i=1
  git -C "$FX" checkout -q -B capfeat refs/remotes/origin/master || { echo "fixture: checkout capfeat failed" >&2; exit 1; }
  : > "$FX/src/lib/caps.rs"
  while [[ $i -le 45 ]]; do
    printf 'pub fn name_%03d() {}\n' "$i" >> "$FX/src/lib/caps.rs"
    i=$((i + 1))
  done
  commit_all capfeat
}

make_nomatch() {   # only README.md changes: no src/ change, no root target changed
  git -C "$FX" checkout -q -B nomatch refs/remotes/origin/master || { echo "fixture: checkout nomatch failed" >&2; exit 1; }
  printf '# fixture, reworded\n' > "$FX/README.md"
  commit_all nomatch
}

make_fixture
make_feature
make_capfeat
make_nomatch
BASE_SHA=$(git -C "$FX" rev-parse refs/remotes/origin/master) || { echo "fixture: no origin/master" >&2; exit 1; }
use_branch feature/root

# ── helpers ─────────────────────────────────────────────────────────────────────
SC_FAILS=""
sc_check() { [[ "$2" -eq 0 ]] || SC_FAILS="$SC_FAILS $1"; }   # <name> <status>
run_root() {   # [args...] -> $OUT $RC: velo-root-tests, the tool under test
  OUT=$("$ROOT_UNDER_TEST" "$@" 2>&1); RC=$?
}
listed()   { grep -q "^$1  (" <<<"$OUT"; }      # a --list line for <target>
out_has()  { grep -qF -- "$1" <<<"$OUT"; }       # the output mentions <fixed string>
out_line() { grep -qxF -- "$1" <<<"$OUT"; }      # the output has this line exactly
ncalls()   { local n; n=$(grep -cF -- "$1" "$2" 2>/dev/null); echo "${n:-0}"; }   # <fixed string> <log> -> matching lines

# ── A: which root targets are selected ──────────────────────────────────────────
sc_a_selection() {
  SC_FAILS=""
  use_branch feature/root
  rm -f "$CARGO_LOG"
  run_root --list "$FX"
  [[ $RC -eq 0 ]];                                    sc_check list-exits-0 $?
  listed root_stem;                                   sc_check A1-a-changed-stem-selects-the-target-that-mentions-it $?
  listed root_removed;                                sc_check A5-a-removed-name-selects-the-target-that-mentions-it $?
  listed root_added;                                  sc_check A4-an-added-name-selects-the-target-that-mentions-it $?
  listed root_renamed;                                sc_check A6-the-old-name-of-a-rename-selects-its-target $?
  listed root_dir;                                    sc_check A7-a-mod-rs-directory-name-selects-its-target $?
  listed root_changed;                                sc_check A8-a-root-target-the-pr-changed-is-always-selected $?
  ! listed root_super;                                sc_check A2-whole-words-only $?
  ! listed root_plain;                                sc_check A3-an-unrelated-target-is-not-selected $?
  ! listed mod;                                       sc_check A9-tests-mod-rs-is-never-a-target $?
  ! out_has nested;                                   sc_check A10-a-subdirectory-target-is-not-a-root-target $?
  [[ "$(ncalls "--test" "$CARGO_LOG")" == "0" ]];     sc_check A11-list-runs-nothing $?
}

sc_a_cap() {
  SC_FAILS=""
  use_branch capfeat
  run_root --list "$FX"
  [[ $RC -eq 0 ]];                                    sc_check list-exits-0 $?
  out_has "only the first 40 are matched";            sc_check A12-the-note-says-where-the-cap-is $?
  ! listed root_cap;                                  sc_check A12-a-name-past-the-cap-selects-nothing $?
}

sc_a_none() {
  SC_FAILS=""
  use_branch nomatch
  rm -f "$CARGO_LOG"
  run_root --list "$FX"
  [[ $RC -eq 0 ]];                                    sc_check A13-list-exits-0 $?
  out_line "no root test target references the change"; sc_check A13-one-line-says-so $?
  run_root "$FX"
  [[ $RC -eq 0 ]];                                    sc_check A13-run-exits-0 $?
  [[ "$(ncalls "--test" "$CARGO_LOG")" == "0" ]];     sc_check A13-nothing-is-run $?
}

# ── R: the selected targets run, each on its own ────────────────────────────────
SIX="root_stem root_removed root_added root_renamed root_dir root_changed"

sc_r_run_pass() {
  SC_FAILS=""
  use_branch feature/root
  rm -f "$CARGO_LOG" "$CARGO_FAIL"
  run_root "$FX"
  [[ $RC -eq 0 ]];                                    sc_check R-exits-0-when-every-target-passes $?
  local t
  for t in $SIX; do
    out_line "PASS $t"
    sc_check "R-PASS-$t" $?
  done
  [[ "$(ncalls "--test" "$CARGO_LOG")" == "6" ]];     sc_check R-only-the-six-selected-targets-run $?
}

sc_r_run_fail() {
  SC_FAILS=""
  use_branch feature/root
  rm -f "$CARGO_LOG"
  printf 'root_added\n' > "$CARGO_FAIL"
  run_root "$FX"
  rm -f "$CARGO_FAIL"
  [[ $RC -eq 1 ]];                                    sc_check R-exits-1-when-a-target-fails $?
  out_line "FAIL root_added";                         sc_check R-names-the-failed-target $?
  out_line "PASS root_stem";                          sc_check R-the-other-targets-still-run $?
  [[ "$(ncalls "--test" "$CARGO_LOG")" == "6" ]];     sc_check R-no-fail-fast $?
}

# ── B: refusals exit 2 ──────────────────────────────────────────────────────────
sc_b_usage() {
  SC_FAILS=""
  mkdir -p "$TMPD/notgit"
  run_root
  [[ $RC -eq 2 ]];                                    sc_check B1-no-worktree-exits-2 $?
  run_root "$FX" origin/master extra
  [[ $RC -eq 2 ]];                                    sc_check B2-a-third-argument-exits-2 $?
  run_root --bogus "$FX"
  [[ $RC -eq 2 ]];                                    sc_check B3-an-unknown-flag-exits-2 $?
  # The runner's temp dir can sit inside a checkout: stop git from walking up to it.
  GIT_CEILING_DIRECTORIES="$TMPD" run_root "$TMPD/notgit"
  [[ $RC -eq 2 ]];                                    sc_check B4-a-directory-that-is-no-worktree-exits-2 $?
  out_has "is not a git worktree";                    sc_check B4-and-says-so $?
  run_root "$FX" nope/none
  [[ $RC -eq 2 ]];                                    sc_check B5-a-base-ref-not-in-the-repository-exits-2 $?
  out_has "is not in the repository";                 sc_check B5-and-says-so $?
}

# ── H: the hook in velo-gate-run ────────────────────────────────────────────────
# The fixture's feature branch is the PR's worktree: velo-gate-run runs from it, as an operator's round does.
cat > "$SCOPE" <<'EOF'
# Scope

## Why

The root test targets are checked before the gate launches.

## ATTACK

- D1 the root targets a change can break run before a gate launches.
EOF

reset_gate() {
  rm -rf "$VELO_STATE" "$TASK_VERDICTS"
  mkdir -p "$VELO_STATE/gate"
  rm -f "$GATE_CALLS" "$TASK_CALLS" "$CARGO_LOG" "$CARGO_FAIL" "$GH_FAIL_ONCE"
  use_branch feature/root
}

run_gate() {   # -> $OUT $RC: velo-gate-run for #$TPR, from the PR's worktree
  OUT=$(cd "$FX" && VELO_PR_GATE_BIN="$TMPD/bin/velo-pr-gate" VELO_TASK_BIN="$TMPD/bin/velo-task" \
    bash "$RUN_UNDER_TEST" "$TPR" "$SCOPE" 2>&1); RC=$?
  printf '%s\n' "$OUT" > "$TMPD/gate.out"
}

sc_h1_failing_root_target_refuses_the_round() {
  SC_FAILS=""
  reset_gate
  printf 'root_added\n' > "$CARGO_FAIL"
  run_gate
  [[ $RC -ne 0 ]];                                    sc_check H1-refused-with-a-nonzero-exit $?
  out_has "FAIL root_added";                          sc_check H1-names-the-failed-target $?
  out_has "the gate was NOT launched";                sc_check H1-says-the-gate-was-not-launched $?
  [[ "$(ncalls "$TPR $SCOPE --exec --wait" "$GATE_CALLS")" == "0" ]]; sc_check H1-the-review-gate-never-launched $?
}

sc_h2_passing_root_targets_launch_the_round() {
  SC_FAILS=""
  reset_gate
  run_gate
  [[ $RC -eq 0 ]];                                    sc_check H2-round-exits-0 $?
  [[ "$(ncalls "$TPR $SCOPE --exec --wait" "$GATE_CALLS")" == "1" ]]; sc_check H2-the-gate-launched-once $?
  out_has "root test targets: nothing failed";        sc_check H2-the-check-is-reported $?
}

sc_h3_skip_runs_nothing_and_says_so() {
  SC_FAILS=""
  reset_gate
  printf 'root_added\n' > "$CARGO_FAIL"
  export VELO_SKIP_ROOT_TESTS=1
  run_gate
  unset VELO_SKIP_ROOT_TESTS
  [[ $RC -eq 0 ]];                                    sc_check H3-round-exits-0 $?
  out_has "root test targets NOT checked";            sc_check H3-says-the-check-was-skipped $?
  [[ "$(ncalls "--test" "$CARGO_LOG")" == "0" ]];     sc_check H3-no-target-ran $?
  [[ "$(ncalls "$TPR $SCOPE --exec --wait" "$GATE_CALLS")" == "1" ]]; sc_check H3-the-gate-launched $?
}

sc_h4_a_check_that_cannot_run_refuses_the_round() {
  SC_FAILS=""
  reset_gate
  git -C "$FX" update-ref -d refs/remotes/origin/master || SC_FAILS="$SC_FAILS H4-fixture-ref-delete"
  run_gate
  git -C "$FX" update-ref refs/remotes/origin/master "$BASE_SHA" || { echo "fixture: restoring origin/master failed" >&2; exit 1; }
  [[ $RC -ne 0 ]];                                    sc_check H4-refused-with-a-nonzero-exit $?
  out_has "velo-root-tests exit 2";                   sc_check H4-the-check-that-could-not-run-is-named $?
  out_has "the gate was NOT launched";                sc_check H4-says-the-gate-was-not-launched $?
  [[ "$(ncalls "$TPR $SCOPE --exec --wait" "$GATE_CALLS")" == "0" ]]; sc_check H4-the-review-gate-never-launched $?
}

sc_h5_runs_the_pr_worktree_against_origin_master() {
  SC_FAILS=""
  reset_gate
  run_gate
  out_has "root test targets of origin/master...HEAD"; sc_check H5-diffs-against-origin-master $?
  grep -qF "/fx/Cargo.toml" "$CARGO_LOG" 2>/dev/null; sc_check H5-the-pr-worktree-is-the-tree-tested $?
}

sc_h6_a_transient_gh_failure_is_retried() {
  SC_FAILS=""
  reset_gate
  : > "$GH_FAIL_ONCE"
  run_gate
  rm -f "$GH_FAIL_ONCE"
  [[ $RC -eq 0 ]];                                    sc_check H6-round-exits-0 $?
  [[ "$(ncalls "$TPR $SCOPE --exec --wait" "$GATE_CALLS")" == "1" ]]; sc_check H6-the-gate-launched-after-the-retry $?
}

run_scenarios() {
  local s fn name
  for s in "$@"; do
    fn="${s%%::*}"; name="${s#*::}"
    SC_FAILS=""
    "$fn"
    if [[ -z "$SC_FAILS" ]]; then ok "$name"; else fail "$name — failures:$SC_FAILS"; fi
  done
}

echo "velo-root-tests: the root targets a change can break (D1)"
run_scenarios \
  "sc_a_selection::A1-A11 the selected root targets are the ones a change can break, and only those" \
  "sc_a_cap::A12 at most 40 names are matched, and a note says so" \
  "sc_a_none::A13 nothing selected: one line, exit 0, nothing run" \
  "sc_r_run_pass::R the selected targets run one at a time, and all of them pass" \
  "sc_r_run_fail::R a failing target is named, the others still run, and the run exits 1" \
  "sc_b_usage::B usage and refusals exit 2" \
  "sc_h1_failing_root_target_refuses_the_round::H1 a failing root target refuses the round before the gate launches" \
  "sc_h2_passing_root_targets_launch_the_round::H2 passing root targets launch the round" \
  "sc_h3_skip_runs_nothing_and_says_so::H3 VELO_SKIP_ROOT_TESTS=1 runs nothing and says so" \
  "sc_h4_a_check_that_cannot_run_refuses_the_round::H4 a check that cannot run refuses the round" \
  "sc_h5_runs_the_pr_worktree_against_origin_master::H5 the check runs in the PR worktree against origin/master" \
  "sc_h6_a_transient_gh_failure_is_retried::H6 a transient gh failure on the head branch is retried, not a refusal"

# ═════════════════════════════════════════════════════════════════════════════
# MUTATION-PROOF — each behaviour goes red when it is removed
# ═════════════════════════════════════════════════════════════════════════════
echo
echo "mutation proofs"
mutate_copy() {   # <src> <dst> <anchor> <replacement>: the anchor must occur exactly once
  python3 - "$1" "$2" "$3" "$4" <<'PY'
import sys
src, dst, old, new = sys.argv[1:]
t = open(src).read()
assert t.count(old) == 1, f"mutation anchor must occur exactly once, found {t.count(old)}: {old!r}"
open(dst, "w").write(t.replace(old, new, 1))
PY
}

prove_root() {   # <label> <scenario> <anchor> <replacement>: the scenario goes RED on velo-root-tests without the behaviour
  local label="$1" fn="$2" red
  if ! mutate_copy "$ROOT_REAL" "$TMPD/mut/velo-root-tests" "$3" "$4"; then
    fail "MUTATION-PROOF $label: anchor not found exactly once — did velo-root-tests change shape?"; return
  fi
  chmod 755 "$TMPD/mut/velo-root-tests"
  ROOT_UNDER_TEST="$TMPD/mut/velo-root-tests"; "$fn"; red="$SC_FAILS"
  ROOT_UNDER_TEST="$ROOT_REAL"; "$fn"
  if [[ -n "$red" && -z "$SC_FAILS" ]]; then
    ok "MUTATION-PROOF $label: red with the behaviour removed ($red ), green restored"
  elif [[ -z "$red" ]]; then
    fail "MUTATION-PROOF $label: stayed GREEN with the behaviour removed — $fn does not pin it"
  else
    fail "MUTATION-PROOF $label: the real script is red too:$SC_FAILS"
  fi
}

prove_run() {   # <label> <scenario> <anchor> <replacement>: the scenario goes RED on velo-gate-run without the hook behaviour
  local label="$1" fn="$2" red
  if ! mutate_copy "$RUN_REAL" "$TMPD/mut/velo-gate-run" "$3" "$4"; then
    fail "MUTATION-PROOF $label: anchor not found exactly once — did velo-gate-run change shape?"; return
  fi
  chmod 755 "$TMPD/mut/velo-gate-run"
  RUN_UNDER_TEST="$TMPD/mut/velo-gate-run"; "$fn"; red="$SC_FAILS"
  RUN_UNDER_TEST="$RUN_REAL"; "$fn"
  if [[ -n "$red" && -z "$SC_FAILS" ]]; then
    ok "MUTATION-PROOF $label: red with the behaviour removed ($red ), green restored"
  elif [[ -z "$red" ]]; then
    fail "MUTATION-PROOF $label: stayed GREEN with the behaviour removed — $fn does not pin it"
  else
    fail "MUTATION-PROOF $label: the real script is red too:$SC_FAILS"
  fi
}

prove_root "A2 whole words only (grep -w)" sc_a_selection 'grep -owF' 'grep -oF'
prove_root "A1 a changed src/ stem selects the targets that mention it" sc_a_selection \
  'if [[ $HAVE_TERMS -eq 1 ]]; then' 'if [[ $HAVE_TERMS -eq 7 ]]; then'
prove_root "A8 a root target the PR changed is always selected" sc_a_selection \
  'if grep -qxF "tests/$b" <<<"$ROOT_CHANGED"; then' 'if false; then'
prove_root "A4/A5 the fn/struct/enum names the diff adds or removes" sc_a_selection \
  '"$TERMS" "$NAMES" | grep' '"$TERMS" "" | grep'
prove_root "A6 a rename counts the old name (--no-renames)" sc_a_selection \
  'diff --no-renames --name-only' 'diff --name-only'
prove_root "A7 a mod.rs's directory name is a term" sc_a_selection \
  'TERMS="$TERMS${d##*/}"' 'TERMS="$TERMS"'
prove_root "A9 tests/mod.rs is never a target" sc_a_selection \
  '[[ "$b" == mod.rs ]] && continue' '[[ "$b" == zz.rs ]] && continue'
prove_root "A10 only the root tests/*.rs are targets" sc_a_selection \
  'for f in "$WT"/tests/*.rs; do' 'for f in "$WT"/tests/*.rs "$WT"/tests/*/*.rs; do'
prove_root "A11 --list selects and prints, and runs nothing" sc_a_selection \
  'if [[ $LIST -eq 1 ]]; then' 'if [[ $LIST -eq 9 ]]; then'
prove_root "A12 at most 40 names are matched" sc_a_cap 'MAX_NAMES=40' 'MAX_NAMES=400'
prove_root "R a failing target fails the run" sc_r_run_fail '    FAILED=1' '    FAILED=0'
prove_root "B2 a third argument is refused" sc_b_usage '          *) usage ;;' '          *) : ;;'
prove_run "H the root targets are checked before the gate launches" sc_h1_failing_root_target_refuses_the_round \
  $'\n[[ -n "$ONLY" ]] || root_tests_gate\n' $'\n'
prove_run "H a failing root target refuses the round (die, not warn)" sc_h1_failing_root_target_refuses_the_round \
  'die "the root test targets of #$PR did not pass' 'warn "the root test targets of #$PR did not pass'
prove_run "H the failing exit status is read" sc_h1_failing_root_target_refuses_the_round \
  '  if [[ $rc -ne 0 ]]; then' '  if [[ $rc -eq 999 ]]; then'
prove_run "H VELO_SKIP_ROOT_TESTS=1 skips the check" sc_h3_skip_runs_nothing_and_says_so \
  'if [[ "${VELO_SKIP_ROOT_TESTS:-0}" == "1" ]]; then' 'if [[ "${VELO_SKIP_ROOT_TESTS_NEVER:-0}" == "1" ]]; then'
prove_run "H a transient gh failure is retried" sc_h6_a_transient_gh_failure_is_retried \
  '  for ((attempt = 1; attempt <= MAX_RETRIES + 1; attempt++)); do' '  for ((attempt = 1; attempt <= 1; attempt++)); do'

echo
[[ $FAILED -eq 0 ]] && echo "all velo-root-tests and root-test hook checks passed" || echo "FAILURES"
exit $FAILED
