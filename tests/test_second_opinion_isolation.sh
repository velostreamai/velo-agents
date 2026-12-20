#!/bin/bash
# velo-gate's second opinion must never run in the PR's own worktree (PR 3323).
#
# The second opinion is a runner whose tools include bash, and bash runs in the runner's --cwd. velo-pr-gate used to start it
# with --cwd at the PR worktree, where a concurrent worker's uncommitted edits were reverted. It now runs in a throwaway detached
# worktree of the gated head (gate/<pr>/second-opinion-wt). velo-gate-run removes that worktree when the leg ends, on every exit,
# and a throwaway that cannot be made skips the leg: it never falls back to the PR worktree.
#
# Every case runs the real scripts in its own sandbox: a repo with a PR worktree holding uncommitted work, PATH stubs for gh,
# codex, the second-opinion runner, velo-gate and velo-task, and a private HOME and state directory. A case's processes are
# killed and its sandbox deleted when it ends. Each check also runs against a copy of the scripts with its behaviour mutated
# out, and must go RED there (the MUTATION-PROOF lines; see mutation-lib.sh).
# Test-mode timeouts (health window, polls, grace, retries): see test-timeouts.sh.
. "$(dirname "${BASH_SOURCE[0]}")/test-timeouts.sh"

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
R="$REPO"
MUT_PATHS="bin/velo-pr-gate bin/velo-gate-run bin/velo-repo-lib.sh bin/velo-local.conf rules/gate-attack-preamble.md"
T=$(mktemp -d)
CASES="$T/cases"
mkdir -p "$CASES"
trap 'rm -rf "$T"' EXIT
PRN=7001
REAL_GIT=$(command -v git)
export REAL_GIT
unset VELO_REPO VELO_GATE_REPO VELO_CHECK_CODE VELO_SECOND_OPINION VELO_GATE_FULL VELO_PR_GATE_BIN VELO_TASK_BIN

. "$HERE/mutation-lib.sh"

# ---- helpers ---------------------------------------------------------------------------------------------------------------

pid_alive() {   # <pid>: 0 while it is a live process (a zombie is not)
  local s
  s=$(ps -o stat= -p "$1" 2>/dev/null | tr -d ' ')
  [[ -n "$s" && "$s" != Z* ]]
}

wait_for() {   # <path> <seconds>: 0 once it exists
  local n=0
  while [[ ! -e "$1" ]]; do
    n=$((n + 1))
    [[ $n -gt $(($2 * 10)) ]] && return 1
    sleep 0.1
  done
  return 0
}

case_done() {   # <sandbox>: stops what the case started (runners, their children, the stubs) and deletes it
  local p
  [[ -n "$1" && -d "$1" ]] || return 0
  for p in $(pgrep -f "$1/" 2>/dev/null); do kill "$p" 2>/dev/null; done
  for p in $(cat "$1/children" 2>/dev/null); do kill "$p" 2>/dev/null; done
  sleep 0.2
  rm -rf "$1"
}

git_commit() {   # <repo> <message>
  git -C "$1" -c user.email=test@example.invalid -c user.name=test -c commit.gpgsign=false commit -q -m "$2"
}

write_stubs() {   # <sandbox>: the fakes the gate scripts reach for, each at the path or on the PATH they are looked up by
  local d="$1"
  cat > "$d/bin/codex" <<'EOF'
#!/bin/bash
# Stub codex, the code-review leg: holds for CODEX_SECS, then writes CODEX_MODE's transcript. verdict: a final message after the
# last bare "codex" line. silent: nothing at all.
sleep "${CODEX_SECS:-2}"
case "${CODEX_MODE:-verdict}" in
  verdict)
    echo "OpenAI Codex stub"
    echo "user"
    echo "brief"
    echo "codex"
    echo "checking the diff"
    echo "codex"
    echo "## Codex review - stub"
    echo "**Verdict:** approve"
    echo "### Findings"
    echo "none" ;;
  silent) : ;;
esac
EOF
  cat > "$d/home/.agents/bin/velo-openrouter-agent" <<'EOF'
#!/bin/bash
# Stub second-opinion runner. Its bash tool runs in --cwd, so this writes where that tool would: into --cwd. Then it holds, as a
# runner does, with a child of its own. Its pid is the one velo-pr-gate records in second-opinion.log.pid.
cwd=""
prev=""
for a in "$@"; do
  if [[ "$prev" == "--cwd" ]]; then cwd="$a"; fi
  prev="$a"
done
printf '%s\n' "$cwd" > "$RUNNER_CWD_FILE.tmp" && mv "$RUNNER_CWD_FILE.tmp" "$RUNNER_CWD_FILE"
printf 'runner clobber\n' > "$cwd/shared.txt"
printf 'ran\n' > "$cwd/ran-here.txt"
sleep 600 &
echo "$!" >> "$RUNNER_CHILDREN"
wait
EOF
  cat > "$d/bin/gh" <<'EOF'
#!/bin/bash
# Stub gh: the `gh pr view` answers the gate scripts read. The head is PR_BRANCH, the base is main, there are no comments.
case "$*" in
  *"--json headRefName"*) echo "$PR_BRANCH" ;;
  *"--json baseRefName"*) echo main ;;
  *) echo "" ;;
esac
EOF
  cat > "$d/home/.agents/bin/velo-gate" <<'EOF'
#!/bin/bash
# Stub velo-gate: the plan for --plan (PLAN_FILE); the gate:running label (--running) is accepted.
case "$*" in
  *--plan*) cat "$PLAN_FILE" ;;
esac
exit 0
EOF
  cat > "$d/bin/velo-task" <<'EOF'
#!/bin/bash
# Stub velo-task: `run` executes the job now, as the daemon would, and records its verdict in VT_DIR; `status` answers
# "<id> <verdict>", the shape cmd_status prints. The id is printed last, as cmd_run does.
case "$1" in
  run)
    id="$2"; shift 2
    while [[ $# -gt 0 && "$1" != "--" ]]; do shift; done
    [[ $# -gt 0 ]] && shift
    "$@"; rc=$?
    if [[ $rc -eq 0 ]]; then v=ok; else v="failed($rc)"; fi
    printf '%s\n' "$v" > "$VT_DIR/$id"
    printf '%s\n' "$id"
    ;;
  status)
    v=$(cat "$VT_DIR/$2" 2>/dev/null)
    printf '%s %s\n' "$2" "${v:-in-flight}"
    ;;
esac
EOF
  chmod +x "$d/bin/codex" "$d/bin/gh" "$d/bin/velo-task" "$d/home/.agents/bin/velo-openrouter-agent" "$d/home/.agents/bin/velo-gate"
}

write_git_failure() {   # <sandbox>: a git first on PATH that fails `git worktree add`, as when the throwaway cannot be made
  mkdir -p "$1/gitbin"
  cat > "$1/gitbin/git" <<'EOF'
#!/bin/bash
# Injected failure: `git worktree add` fails, the way it does when the throwaway cannot be made. Everything else is the real git.
case " $* " in
  *" worktree add "*) echo "fatal: injected worktree add failure" >&2; exit 128 ;;
esac
exec "$REAL_GIT" "$@"
EOF
  chmod +x "$1/gitbin/git"
}

make_sandbox() {   # <case name>: sets SB (the sandbox), PRWT (the PR worktree), GATE_DIR, SO_WT (the throwaway's path), PR_SHA,
  # MAIN_SHA, and exports what the stubs read. The sandbox is removed when the calling case ends.
  SB=$(mktemp -d "$CASES/$1.XXXXXX") || return 1
  trap 'case_done "$SB"' EXIT
  mkdir -p "$SB/repo" "$SB/home/.agents/bin" "$SB/bin" "$SB/state" "$SB/vt" || return 1
  git -C "$SB/repo" init -q || return 1
  git -C "$SB/repo" symbolic-ref HEAD refs/heads/main || return 1
  printf 'original\n' > "$SB/repo/shared.txt"
  git -C "$SB/repo" add shared.txt || return 1
  git_commit "$SB/repo" base || return 1
  MAIN_SHA=$(git -C "$SB/repo" rev-parse HEAD)
  git -C "$SB/repo" update-ref refs/remotes/origin/main "$MAIN_SHA" || return 1
  git -C "$SB/repo" worktree add -q -b "feat/pr-$PRN" "$SB/pr-wt" main || return 1
  printf 'feature\n' > "$SB/pr-wt/feature.txt"
  git -C "$SB/pr-wt" add feature.txt || return 1
  git_commit "$SB/pr-wt" feature || return 1
  PR_SHA=$(git -C "$SB/pr-wt" rev-parse HEAD)
  # Another worker's uncommitted work, in the PR worktree: the edit a runner started there would revert (PR 3323).
  printf 'concurrent edit\n' > "$SB/pr-wt/shared.txt"
  PRWT="$SB/pr-wt"
  GATE_DIR="$SB/state/gate/$PRN"
  SO_WT="$GATE_DIR/second-opinion-wt"
  printf '#%s  stub pr\n  files: 1 (src=0 tests=0)\n  gates needed:\n    - code-review  (independent reviewer)\n' "$PRN" > "$SB/plan.txt"
  printf '# Scope\n\nStub PR: adds feature.txt.\n\n## ATTACK\n\nCheck that the second opinion never touches the PR worktree.\n' > "$SB/scope.md"
  write_stubs "$SB"
  export PR_BRANCH="feat/pr-$PRN" PLAN_FILE="$SB/plan.txt" VT_DIR="$SB/vt" CODEX_MODE=verdict \
         RUNNER_CWD_FILE="$SB/runner-cwd" RUNNER_CHILDREN="$SB/children"
}

run_pr_gate() {   # <sandbox> <scope-file> [flags...]: velo-pr-gate for PRN, from the main checkout as a gate runs it, with the case's stubs first on PATH
  local d="$1"; shift
  ( cd "$d/repo" && env HOME="$d/home" VELO_STATE="$d/state" PATH="$d/gitbin:$d/bin:$PATH" \
      VELO_SECOND_OPINION="${SO_ENABLED:-1}" bash "$R/bin/velo-pr-gate" "$PRN" "$@" )
}

run_round() {   # <sandbox> <scope>: velo-gate-run for PRN, its run step a velo-task stub that runs the job now
  ( cd "$1/repo" && env HOME="$1/home" VELO_STATE="$1/state" PATH="$1/gitbin:$1/bin:$PATH" VELO_SECOND_OPINION=1 VELO_SKIP_ROOT_TESTS=1 \
      VELO_TASK_BIN="$1/bin/velo-task" bash "$R/bin/velo-gate-run" "$PRN" "$2" )
}

prime_brief() {   # <sandbox>: velo-pr-gate writes the review brief (it dispatches nothing), and its ATTACK is filled
  if ! run_pr_gate "$1" "$1/scope.md" --brief-only > "$1/brief.out" 2>&1; then
    echo "FAILED: velo-pr-gate --brief-only failed:"
    sed 's/^/    /' "$1/brief.out"
    return 1
  fi
  local b="$1/state/gate/$PRN/review-brief.md"
  if [[ ! -f "$b" ]]; then echo "FAILED: no brief was written at $b"; return 1; fi
  awk '/^<<< /{ if (!done) { print "Check that the second opinion never touches the PR worktree."; done = 1 } next } { print }' \
    "$b" > "$b.tmp" && mv "$b.tmp" "$b"
}

assert_leg_reaped() {   # <sandbox>: the throwaway is gone from disk and from git, and its runner is not alive
  local pid
  if [[ -e "$SO_WT" || -L "$SO_WT" ]]; then echo "FAILED: the throwaway $SO_WT survived the round"; return 1; fi
  git -C "$1/repo" worktree list --porcelain > "$1/worktrees.txt"
  if grep -q 'second-opinion-wt' "$1/worktrees.txt"; then echo "FAILED: git still lists the throwaway as a worktree"; return 1; fi
  pid=$(cat "$GATE_DIR/second-opinion.log.pid" 2>/dev/null)
  if [[ -z "$pid" ]]; then echo "FAILED: no second-opinion pid file, so the leg's reap cannot be checked"; return 1; fi
  if pid_alive "$pid"; then echo "FAILED: the second opinion (pid $pid) is still running"; return 1; fi
  return 0
}

# ---- the checks ------------------------------------------------------------------------------------------------------------

# The runner's --cwd is the throwaway, never the PR worktree.
t_runner_cwd_is_throwaway() {
  make_sandbox runner-cwd || return 1
  prime_brief "$SB" || return 1
  if ! run_pr_gate "$SB" "$SB/scope.md" --wait > "$SB/run.out" 2>&1; then
    echo "FAILED: velo-pr-gate --wait failed:"; sed 's/^/    /' "$SB/run.out"; return 1
  fi
  wait_for "$RUNNER_CWD_FILE" 10 || { echo "FAILED: the second-opinion runner never started"; return 1; }
  if [[ "$(cat "$RUNNER_CWD_FILE")" != "$SO_WT" ]]; then
    echo "FAILED: the runner's --cwd is '$(cat "$RUNNER_CWD_FILE")', not the throwaway '$SO_WT'"
    return 1
  fi
  return 0
}

# What the runner writes lands in the throwaway, and the PR worktree's uncommitted edit survives it.
t_runner_writes_isolated() {
  make_sandbox runner-writes || return 1
  prime_brief "$SB" || return 1
  if ! run_pr_gate "$SB" "$SB/scope.md" --wait > "$SB/run.out" 2>&1; then
    echo "FAILED: velo-pr-gate --wait failed:"; sed 's/^/    /' "$SB/run.out"; return 1
  fi
  wait_for "$RUNNER_CWD_FILE" 10 || { echo "FAILED: the second-opinion runner never started"; return 1; }
  sleep 1   # the runner writes its marker files straight after it records its cwd
  if [[ -e "$PRWT/ran-here.txt" ]]; then echo "FAILED: the runner wrote a file into the PR worktree"; return 1; fi
  if [[ "$(cat "$PRWT/shared.txt")" != "concurrent edit" ]]; then
    echo "FAILED: the runner overwrote the PR worktree's uncommitted edit (shared.txt now reads '$(cat "$PRWT/shared.txt")')"
    return 1
  fi
  wait_for "$SO_WT/ran-here.txt" 5 || { echo "FAILED: the runner wrote nothing into its throwaway $SO_WT"; return 1; }
  return 0
}

# The throwaway is a detached checkout of the head the gate reviews, not of origin/main or any branch.
t_throwaway_is_gated_head() {
  make_sandbox gated-head || return 1
  prime_brief "$SB" || return 1
  if ! run_pr_gate "$SB" "$SB/scope.md" --wait > "$SB/run.out" 2>&1; then
    echo "FAILED: velo-pr-gate --wait failed:"; sed 's/^/    /' "$SB/run.out"; return 1
  fi
  if [[ ! -d "$SO_WT" ]]; then echo "FAILED: no throwaway worktree at $SO_WT"; return 1; fi
  local got
  got=$(git -C "$SO_WT" rev-parse HEAD 2>/dev/null)
  if [[ "$got" != "$PR_SHA" ]]; then echo "FAILED: the throwaway is at '$got', not the gated head $PR_SHA"; return 1; fi
  if [[ -n "$(git -C "$SO_WT" symbolic-ref -q HEAD 2>/dev/null)" ]]; then
    echo "FAILED: the throwaway is on a branch; it must be detached"
    return 1
  fi
  return 0
}

# A throwaway left by a round that was never reaped is removed and made again, so the add does not refuse the path.
t_stale_throwaway_replaced() {
  make_sandbox stale-throwaway || return 1
  mkdir -p "$GATE_DIR"
  git -C "$PRWT" worktree add -q --detach "$SO_WT" "$MAIN_SHA" || { echo "FAILED: could not plant the stale throwaway"; return 1; }
  printf 'stale\n' > "$SO_WT/stale.txt"
  prime_brief "$SB" || return 1
  if ! run_pr_gate "$SB" "$SB/scope.md" --wait > "$SB/run.out" 2>&1; then
    echo "FAILED: velo-pr-gate --wait failed:"; sed 's/^/    /' "$SB/run.out"; return 1
  fi
  if [[ -e "$SO_WT/stale.txt" ]]; then echo "FAILED: the stale throwaway was kept: stale.txt is still in $SO_WT"; return 1; fi
  wait_for "$RUNNER_CWD_FILE" 10 || { echo "FAILED: no runner started over the replaced throwaway"; return 1; }
  if [[ "$(git -C "$SO_WT" rev-parse HEAD 2>/dev/null)" != "$PR_SHA" ]]; then
    echo "FAILED: the replacement throwaway is not at the gated head"
    return 1
  fi
  return 0
}

# A failed add skips the leg and says so, and code-review is still dispatched.
t_add_failure_warns() {
  make_sandbox add-fails-warns || return 1
  write_git_failure "$SB"
  prime_brief "$SB" || return 1
  if ! run_pr_gate "$SB" "$SB/scope.md" --wait > "$SB/run.out" 2>&1; then
    echo "FAILED: velo-pr-gate --wait failed when the leg was skipped:"; sed 's/^/    /' "$SB/run.out"; return 1
  fi
  if ! grep -q 'second opinion SKIPPED' "$SB/run.out"; then
    echo "FAILED: the skipped leg is not announced: no 'second opinion SKIPPED' warning"
    return 1
  fi
  if [[ ! -e "$GATE_DIR/review.log.pid" ]]; then echo "FAILED: code-review was not dispatched after the leg was skipped"; return 1; fi
  sleep 2
  if [[ -e "$RUNNER_CWD_FILE" ]]; then echo "FAILED: a runner started although its throwaway could not be made"; return 1; fi
  return 0
}

# A failed add never starts the leg in the PR worktree instead.
t_add_failure_never_pr_worktree() {
  make_sandbox add-fails-no-fallback || return 1
  write_git_failure "$SB"
  prime_brief "$SB" || return 1
  if ! run_pr_gate "$SB" "$SB/scope.md" --wait > "$SB/run.out" 2>&1; then
    echo "FAILED: velo-pr-gate --wait failed when the leg was skipped:"; sed 's/^/    /' "$SB/run.out"; return 1
  fi
  sleep 2
  if [[ -e "$RUNNER_CWD_FILE" ]]; then
    echo "FAILED: a runner started in '$(cat "$RUNNER_CWD_FILE")' after its throwaway could not be made"
    return 1
  fi
  if [[ "$(cat "$PRWT/shared.txt")" != "concurrent edit" ]]; then echo "FAILED: the PR worktree was written to"; return 1; fi
  return 0
}

# velo-gate-run removes the throwaway when the round ends: the reap kills the leg, then removes its worktree.
t_reap_removes_throwaway() {
  make_sandbox reap-round || return 1
  run_round "$SB" "$SB/scope.md" > "$SB/round.out" 2>&1
  local rc=$?
  if [[ $rc -ne 0 ]]; then
    echo "FAILED: velo-gate-run exited $rc:"; tail -n 15 "$SB/round.out" | sed 's/^/    /'; return 1
  fi
  if [[ ! -e "$RUNNER_CWD_FILE" ]]; then echo "FAILED: no second opinion was started, so the reap had nothing to test"; return 1; fi
  if ! grep -q 'KILLED' "$GATE_DIR/second-opinion.log" 2>/dev/null; then
    echo "FAILED: the leg was not reaped by the round (no KILLED line in its log)"
    return 1
  fi
  assert_leg_reaped "$SB" || return 1
  return 0
}

# The EXIT trap reaps the leg when the round dies before its verdict: here, Codex wrote nothing.
t_exit_trap_removes_throwaway() {
  make_sandbox exit-trap || return 1
  export CODEX_MODE=silent
  run_round "$SB" "$SB/scope.md" > "$SB/round.out" 2>&1
  local rc=$?
  if [[ $rc -eq 0 ]]; then echo "FAILED: velo-gate-run succeeded although Codex wrote nothing"; return 1; fi
  if ! grep -q 'Codex log is missing or empty' "$SB/round.out"; then
    echo "FAILED: the round did not stop on the empty Codex log:"; tail -n 15 "$SB/round.out" | sed 's/^/    /'
    return 1
  fi
  if [[ ! -e "$RUNNER_CWD_FILE" ]]; then echo "FAILED: no second opinion was started, so the exit had nothing to reap"; return 1; fi
  assert_leg_reaped "$SB" || return 1
  return 0
}

# Removing a throwaway keeps it while a live leg still runs in it: a directory deleted under a live process breaks it.
t_removal_keeps_live_leg() {
  # Not local: the EXIT trap below runs after this function has returned, and reads these.
  keep=$(mktemp -d "$CASES/keep.XXXXXX") || return 1
  trap 'kill "$live" 2>/dev/null; case_done "$keep"' EXIT
  mkdir -p "$keep/gate/second-opinion-wt" || return 1
  sed -n '/^remove_second_opinion_wt()/,/^}/p' "$R/bin/velo-gate-run" > "$keep/fn.sh"
  if [[ ! -s "$keep/fn.sh" ]]; then echo "FAILED: could not extract remove_second_opinion_wt from velo-gate-run"; return 1; fi
  sleep 60 &
  live=$!
  printf '%s\n' "$live" > "$keep/gate/second-opinion.log.pid"
  bash -c 'warn() { printf "warn: %s\n" "$*"; }; GATE_DIR="$1"; . "$2"; remove_second_opinion_wt' _ "$keep/gate" "$keep/fn.sh" \
    > "$keep/out.txt" 2>&1
  if [[ ! -d "$keep/gate/second-opinion-wt" ]]; then
    echo "FAILED: the throwaway was removed under a live second opinion"; return 1
  fi
  if ! grep -q 'still alive' "$keep/out.txt"; then
    echo "FAILED: no warning that the live leg kept its worktree:"; sed 's/^/    /' "$keep/out.txt"; return 1
  fi
  return 0
}

# VELO_SECOND_OPINION=0 starts nothing: no runner, no throwaway, no pid file.
t_switch_off_creates_nothing() {
  make_sandbox switch-off || return 1
  prime_brief "$SB" || return 1
  if ! SO_ENABLED=0 run_pr_gate "$SB" "$SB/scope.md" --wait > "$SB/run.out" 2>&1; then
    echo "FAILED: velo-pr-gate --wait failed:"; sed 's/^/    /' "$SB/run.out"; return 1
  fi
  sleep 2
  if [[ -e "$RUNNER_CWD_FILE" ]]; then echo "FAILED: a second opinion ran with VELO_SECOND_OPINION=0"; return 1; fi
  if [[ -e "$SO_WT" || -L "$SO_WT" ]]; then echo "FAILED: a throwaway worktree was made with VELO_SECOND_OPINION=0"; return 1; fi
  if [[ -e "$GATE_DIR/second-opinion.log.pid" ]]; then echo "FAILED: a second-opinion pid file was written with VELO_SECOND_OPINION=0"; return 1; fi
  return 0
}

check "the runner's --cwd is the throwaway worktree" t_runner_cwd_is_throwaway
check "the runner writes into the throwaway, and the PR worktree's uncommitted edit survives" t_runner_writes_isolated
check "the throwaway is a detached checkout of the gated head" t_throwaway_is_gated_head
check "a stale throwaway from an unreaped round is replaced" t_stale_throwaway_replaced
check "a failed throwaway add skips the leg with a warning, and code-review still runs" t_add_failure_warns
check "a failed throwaway add never starts the leg in the PR worktree" t_add_failure_never_pr_worktree
check "velo-gate-run removes the throwaway when the round ends (the reap)" t_reap_removes_throwaway
check "velo-gate-run removes the throwaway on an early exit (the EXIT trap)" t_exit_trap_removes_throwaway
check "removing a throwaway keeps it while a live leg runs in it" t_removal_keeps_live_leg
check "VELO_SECOND_OPINION=0 creates no runner, no throwaway and no pid file" t_switch_off_creates_nothing

prove "the runner is started with --cwd at the PR worktree" t_runner_cwd_is_throwaway \
  bin/velo-pr-gate '--cwd "$SO_WT" \' '--cwd "$WTPATH" \'
prove "the runner is started with --cwd at the PR worktree (writes)" t_runner_writes_isolated \
  bin/velo-pr-gate '--cwd "$SO_WT" \' '--cwd "$WTPATH" \'
prove "the throwaway is cut from origin/main, not the gated head" t_throwaway_is_gated_head \
  bin/velo-pr-gate 'worktree add --detach "$SO_WT" "$HEAD" 2>&1' 'worktree add --detach "$SO_WT" origin/main 2>&1'
prove "a stale throwaway is not removed before the add" t_stale_throwaway_replaced \
  bin/velo-pr-gate '  if [[ -e "$SO_WT" || -L "$SO_WT" ]]; then' '  if false; then'
prove "a failed add says nothing" t_add_failure_warns \
  bin/velo-pr-gate '    warn "second opinion SKIPPED: could not make a throwaway worktree of $HEAD at $SO_WT ($err)."' '    : "$err"'
prove "a failed add falls back to the PR worktree" t_add_failure_never_pr_worktree \
  bin/velo-pr-gate '    warn "  It is non-blocking, so the gate goes on without it. It does not run in $WTPATH instead."' '    SO_WT="$WTPATH"; return 0'
prove "the round end does not remove the throwaway" t_reap_removes_throwaway \
  bin/velo-gate-run '  remove_second_opinion_wt' '  :'
prove "the EXIT trap does not reap the leg" t_exit_trap_removes_throwaway \
  bin/velo-gate-run "trap 'reap_second_opinion 0' EXIT" ':'
prove "the removal deletes the directory under a live leg" t_removal_keeps_live_leg \
  bin/velo-gate-run '  if [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null; then' '  if false; then'
prove "the second opinion is launched with VELO_SECOND_OPINION=0" t_switch_off_creates_nothing \
  bin/velo-pr-gate '  if [[ "${VELO_SECOND_OPINION:-1}" == "1" ]]; then' '  if true; then'
proofs_finish

echo
if [[ $FAILED -eq 0 && $BAD -eq 0 ]]; then
  echo "all second-opinion isolation checks passed"
  exit 0
fi
echo "FAILURES"
exit 1
