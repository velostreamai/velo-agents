#!/bin/bash
# test_gate_spec_leg.sh — a gate round's check-spec leg, its curated inputs, and the dispatch drift screen.
#
# Three things that each cost a session real time:
#
#   S  the check-spec leg (a local model) ended in a context-summary dump instead of a report (PR 3335): its spec.log
#      had no line starting `# /check-spec`, the round still looked finished, and the only remedy was re-running the
#      whole round, Codex included. velo-gate-run now calls that leg FAILED (loud in the Next block, exit non-zero)
#      and `--only check-spec` re-runs it alone.
#   C  the curated inputs were cut by hand every round. velo-gate-run now writes codex-verdict.md and
#      check-spec-report.md (the last `# /check-spec` line to the end, minus `20YY-MM-DD` log lines) and prints the
#      velo-gate-finish command that names them.
#   D  velo-dispatch's spec-drift screen ('ISSUE MOVED AFTER REVIEW') tripped on a label or an assignee change the
#      tooling itself made, because it compared the issue's updatedAt. It now looks at the last body / title /
#      comment edit, and still refuses a real one.
#
# Layers: the wrapper against a fake velo-pr-gate and velo-task (as test_gate_run_task.sh), `velo-pr-gate --only`
# argument handling on the real script, and the real velo-dispatch --dry-run against a fake gh. Each wrapper
# behaviour is also proved RED on a mutant copy of velo-gate-run (the repo's scripts are never edited).
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/test-timeouts.sh"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BIN="$(cd "$HERE/.." && pwd)/bin"
RUN_REAL="$BIN/velo-gate-run"
PRGATE_REAL="$BIN/velo-pr-gate"
PREAMBLE_REAL="$(cd "$HERE/.." && pwd)/rules/gate-attack-preamble.md"
FAILED=0
ok()   { printf '  ok   %s\n' "$1"; }
fail() { printf '  FAIL %s\n' "$1"; FAILED=1; }

[[ -x "$RUN_REAL" ]] || { fail "velo-gate-run not found or not executable at $RUN_REAL"; exit 1; }
[[ -x "$PRGATE_REAL" ]] || { fail "velo-pr-gate not found or not executable at $PRGATE_REAL"; exit 1; }
[[ -s "$PREAMBLE_REAL" ]] || { fail "the shipped preamble is missing or empty: $PREAMBLE_REAL"; exit 1; }

TPR=$(( 700000 + ($$ % 90000) ))
TMPD=$(mktemp -d)
export VELO_STATE="$TMPD/state"
export VELO_SECOND_OPINION=0
export VELO_CHECK_CODE=sonnet
export VELO_SKIP_ROOT_TESTS=1
GATE_DIR="$VELO_STATE/gate/$TPR"
STUB_DIR="$TMPD/stub"; export STUB_DIR
FAKE_GATE="$TMPD/bin/velo-pr-gate"
FAKE_TASK="$TMPD/bin/velo-task"
export VELO_TASK_BIN="$FAKE_TASK"
TASK_VERDICTS="$TMPD/task-verdicts"; export TASK_VERDICTS
GATE_CALLS="$TMPD/gate-calls.log";   export GATE_CALLS
SCOPE="$TMPD/scope.md"
SC_FAILS=""

cleanup() { rm -rf "$TMPD"; }
trap cleanup EXIT
mkdir -p "$TMPD/bin" "$TMPD/rules" "$TMPD/stub"
cp "$PREAMBLE_REAL" "$TMPD/rules/gate-attack-preamble.md"

sc_check() { [[ "$2" -eq 0 ]] || SC_FAILS="$SC_FAILS $1"; }   # <name> <status>
has_out()  { grep -qF -- "$1" "$TMPD/wrapper.out" 2>/dev/null; }   # <fixed string>
ncalls()   { local n; n=$(grep -cF -- "$1" "$GATE_CALLS" 2>/dev/null); echo "${n:-0}"; }   # <fixed string> -> matching call lines

# Fake velo-pr-gate. plan: a code-review gate and a check-spec gate. run: Codex's log, and a spec.log copied from
# $STUB_DIR/spec.log.src when there is one (a `--only check-spec` run writes spec.log and nothing of Codex's).
cat > "$FAKE_GATE" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$GATE_CALLS"
PRN="$1"; shift
GD="$VELO_STATE/gate/$PRN"; mkdir -p "$GD"
mode=run; only=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --plan)       mode=plan ;;
    --brief-only) mode=brief ;;
    --only)       only="$2"; shift ;;
  esac
  shift
done
case "$mode" in
  plan)
    printf '#%s fake pr\n  gates needed:\n    - code-review  (independent reviewer)\n    - check-spec  (the contract)\n' "$PRN" ;;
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
    printf '%s\n' a1b2c3d > "$GD/gated.sha"
    [[ -f "$STUB_DIR/spec.log.src" ]] && cp "$STUB_DIR/spec.log.src" "$GD/spec.log"
    if [[ -z "$only" ]]; then
      printf 'codex\nthe first turn\ncodex\n**Verdict:** approve\nno findings\n' > "$GD/review.log"
      ( : ) & p=$!; wait "$p"
      printf '%s\n' "$p" > "$GD/review.log.pid"
    fi
    printf 'GATE-RUN-OUTPUT-MARKER\n' ;;
esac
EOF
chmod +x "$FAKE_GATE"

cat > "$FAKE_TASK" <<'EOF'
#!/bin/bash
case "$1" in
  run)
    id="$2"; shift 2
    while [[ $# -gt 0 && "$1" != "--" ]]; do shift; done
    [[ $# -gt 0 ]] && shift
    "$@"; rc=$?
    if [[ $rc -eq 0 ]]; then v=ok; else v="failed($rc)"; fi
    mkdir -p "$TASK_VERDICTS"; printf '%s\n' "$v" > "$TASK_VERDICTS/$id"
    printf '%s\n' "$id" ;;
  status)
    id="${2:-}"; v=$(cat "$TASK_VERDICTS/$id" 2>/dev/null)
    printf '%s %s\n' "$id" "${v:-in-flight}" ;;
esac
EOF
chmod +x "$FAKE_TASK"

reset() {
  rm -rf "$GATE_DIR" "$STUB_DIR" "$TASK_VERDICTS"
  mkdir -p "$STUB_DIR" "$VELO_STATE/gate"
  rm -f "$GATE_CALLS"
  cat > "$SCOPE" <<'EOF'
# Scope

## ATTACK

- the spec leg.
EOF
}

# A spec.log that ends in a real report: runner log lines (timestamped) around and inside it, an earlier draft marker.
write_good_spec_log() {
  cat > "$STUB_DIR/spec.log.src" <<'EOF'
2026-12-21T10:00:00Z runner start
# /check-spec  (a first draft the model abandoned)
draft line
2026-12-21T10:05:00Z tool call: read_file
# /check-spec
verdict: CLOSES
2026-12-21T10:09:00Z tool call: bash
bar 1: met
EOF
}
# A spec.log that is a context-summary dump: it never reaches a `# /check-spec` line.
write_dump_spec_log() {
  cat > "$STUB_DIR/spec.log.src" <<'EOF'
2026-12-21T10:00:00Z runner start
Summary of the conversation so far: the model read the diff and ran out of context.
EOF
}

RUN_UNDER_TEST="$RUN_REAL"
run_wrapper() {   # [args...] -> $OUT $RC (and $TMPD/wrapper.out)
  OUT=$(VELO_PR_GATE_BIN="$FAKE_GATE" bash "$RUN_UNDER_TEST" "$@" 2>&1); RC=$?
  printf '%s\n' "$OUT" > "$TMPD/wrapper.out"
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

echo "velo-gate-run: the check-spec leg, and the curated inputs"

# ── C: the curated inputs ─────────────────────────────────────────────────────
sc_c_curated_inputs() {
  local rep="$GATE_DIR/check-spec-report.md"
  reset; write_good_spec_log
  run_wrapper "$TPR" "$SCOPE"
  [[ $RC -eq 0 ]];                                              sc_check round-exits-0 $?
  [[ "$(cat "$rep" 2>/dev/null)" == $'# /check-spec\nverdict: CLOSES\nbar 1: met' ]]
                                                                sc_check report-is-the-last-marker-to-the-end-minus-timestamps $?
  grep -qF 'no findings' "$GATE_DIR/codex-verdict.md" 2>/dev/null
                                                                sc_check codex-verdict-written $?
  has_out "curated     velo-gate-finish $TPR a1b2c3d --pass|--block --code-review $GATE_DIR/codex-verdict.md --check-spec $rep"
                                                                sc_check finish-command-names-the-curated-paths $?
}

# ── S: a spec.log with no report is a FAILED leg ─────────────────────────────
sc_s_failed_leg_is_loud() {
  reset; write_dump_spec_log
  run_wrapper "$TPR" "$SCOPE"
  [[ $RC -ne 0 ]];                                              sc_check round-exits-non-zero $?
  has_out "check-spec  *** FAILED ***";                         sc_check next-block-says-FAILED $?
  has_out "velo-gate-run $TPR $SCOPE --only check-spec";        sc_check next-block-names-the-rerun-command $?
  [[ ! -e "$GATE_DIR/check-spec-report.md" ]];                  sc_check no-report-is-written $?
  ! has_out "--check-spec";                                     sc_check no-finish-command-names-a-check-spec-report $?
  grep -qF 'no findings' "$GATE_DIR/codex-verdict.md" 2>/dev/null
                                                                sc_check codex-verdict-still-written $?
}

# ── S: --only check-spec re-runs that leg and nothing else ───────────────────
sc_s_only_reruns_the_one_leg() {
  local before
  reset; write_dump_spec_log
  run_wrapper "$TPR" "$SCOPE"                                   # the round whose spec leg failed
  before=$(cat "$GATE_DIR/codex-verdict.md" 2>/dev/null)
  cp "$GATE_DIR/review.log" "$TMPD/review.log.round1"
  : > "$GATE_CALLS"
  write_good_spec_log
  run_wrapper "$TPR" "$SCOPE" --only check-spec
  [[ $RC -eq 0 ]];                                              sc_check rerun-exits-0 $?
  [[ "$(ncalls "--exec --wait --only check-spec")" == "1" ]];   sc_check gate-run-once-with-only $?
  [[ "$(ncalls "--brief-only")" == "0" ]];                      sc_check no-brief-step $?
  cmp -s "$GATE_DIR/review.log" "$TMPD/review.log.round1";      sc_check codex-log-untouched $?
  [[ "$(cat "$GATE_DIR/codex-verdict.md" 2>/dev/null)" == "$before" ]]
                                                                sc_check codex-verdict-untouched $?
  [[ ! -e "$GATE_DIR/codex-verdict.md.prev" ]];                 sc_check codex-files-not-moved-aside $?
  grep -qF 'verdict: CLOSES' "$GATE_DIR/check-spec-report.md" 2>/dev/null
                                                                sc_check report-written-from-the-rerun $?
  has_out "curated     velo-gate-finish $TPR a1b2c3d --pass|--block --code-review $GATE_DIR/codex-verdict.md --check-spec $GATE_DIR/check-spec-report.md"
                                                                sc_check finish-command-complete $?
}

# --only that fails again is still FAILED.
sc_s_only_failing_again_is_failed() {
  reset; write_dump_spec_log
  run_wrapper "$TPR" "$SCOPE" --only check-spec
  [[ $RC -ne 0 ]];                                              sc_check rerun-exits-non-zero $?
  has_out "check-spec  *** FAILED ***";                         sc_check says-FAILED $?
}

sc_s_only_rejects_other_legs() {
  reset
  run_wrapper "$TPR" "$SCOPE" --only code-review
  [[ $RC -ne 0 ]];                                              sc_check refused $?
  has_out "--only takes 'check-spec'";                          sc_check says-why $?
  [[ ! -s "$GATE_CALLS" ]];                                     sc_check nothing-ran $?
}

run_scenarios \
  "sc_c_curated_inputs::the curated inputs are written and the finish command names them" \
  "sc_s_failed_leg_is_loud::a spec.log with no '# /check-spec' line is a FAILED leg, loudly" \
  "sc_s_only_reruns_the_one_leg::--only check-spec re-runs that leg without Codex, the brief or Codex's files" \
  "sc_s_only_failing_again_is_failed::a re-run whose spec.log still has no report is FAILED again" \
  "sc_s_only_rejects_other_legs::--only takes check-spec and nothing else"

echo "velo-pr-gate: --only"
OUT=$(bash "$PRGATE_REAL" "$TPR" "$SCOPE" --only code-review 2>&1); RC=$?
if [[ $RC -ne 0 && "$OUT" == *"--only takes 'check-spec'"* ]]; then ok "an unknown --only leg is refused before anything runs"
else fail "an unknown --only leg was not refused (rc=$RC): $OUT"; fi
OUT=$(bash "$PRGATE_REAL" "$TPR" "$SCOPE" --only 2>&1); RC=$?
if [[ $RC -ne 0 && "$OUT" == *"--only needs a value"* ]]; then ok "--only with no value is refused"
else fail "--only with no value was not refused (rc=$RC): $OUT"; fi
# With --only check-spec the plan's other gates are zeroed, so no brief, no Codex and no check-code leg launch, and the
# round's gated.sha and check-code record are kept. Pinned in the source: the real script needs gh and a worktree.
grep -qF 'NEEDS_REVIEW=0; NEEDS_CODE=0' "$PRGATE_REAL" && grep -qF 'if [[ "$ONLY" == "check-spec" ]]; then' "$PRGATE_REAL"
if [[ $? -eq 0 ]]; then ok "--only check-spec zeroes the code-review and check-code legs"; else fail "--only check-spec no longer zeroes the other legs"; fi
grep -qF '[[ -n "$ONLY" ]] || rm -f "$CODE_BY_FILE" "$CODE_AGENT_PROMPT"' "$PRGATE_REAL"
if [[ $? -eq 0 ]]; then ok "--only keeps the check-code record"; else fail "--only clears the check-code record"; fi
grep -qF 'printf '"'"'%s\n'"'"' "$PREV_GATED_SHA" > "$GATE_DIR/gated.sha"' "$PRGATE_REAL"
if [[ $? -eq 0 ]]; then ok "--only keeps the round's gated.sha"; else fail "--only re-stamps the round's gated.sha"; fi

# ═════════════════════════════════════════════════════════════════════════════
# D: the dispatch drift screen
# ═════════════════════════════════════════════════════════════════════════════
echo "velo-dispatch: spec drift is a body/title/comment edit, not a label or an assignee change"
DH="$TMPD/dhome"; DROOT="$DH/RustroverProjects/velostream"
mkdir -p "$DH/RustroverProjects" "$TMPD/dstate"
git init -q -b master "$TMPD/seed"
git -C "$TMPD/seed" -c user.email=t@t -c user.name=t -c commit.gpgsign=false commit -q --allow-empty -m seed
if ! git clone -q "$TMPD/seed" "$DROOT"; then fail "the scratch clone of the seed repo failed"; fi
DISP_ISS=9200002
WTP="$DH/RustroverProjects/velostream-$DISP_ISS"
BRIEF="$TMPD/dispatch-brief.md"
printf '%s\n' "BRANCH: fix/$DISP_ISS-auto" "WORKTREE: $WTP" 'Do NOT cd into it.' \
  'STOP and report if blocked.' 'Commit after each step.' 'cargo check --no-default-features' \
  'You may commit. Do NOT push.' '## Discovery' 'zg "where the symbol is defined"' 'no structural edit' > "$BRIEF"
BRIEF_SHA=$(shasum -a 256 "$BRIEF" | cut -d' ' -f1)
SKILL="$TMPD/check-code.md"; echo "# fixture skill" > "$SKILL"
REVIEWED_AT="2026-10-11T06:00:00Z"
mkdir -p "$DROOT/.agents/tasks"
printf '{\n  "issue": %s,\n  "worker": "local",\n  "design": "pinned",\n  "evidence": "code",\n  "reviewed": {"by": "tester", "at": "%s", "brief_sha256": "%s"}\n}\n' \
  "$DISP_ISS" "$REVIEWED_AT" "$BRIEF_SHA" > "$DROOT/.agents/tasks/$DISP_ISS.json"
cat > "$TMPD/stub/gh" <<'STUB'
#!/bin/bash
ARGS="$*"
echo "$ARGS" >> "$GH_LOG"
case "$ARGS" in
  "issue view "*)
    if [[ "$ARGS" == *" --jq "* ]]; then jq -r "${ARGS##* --jq }" <<<"$GH_STATE_JSON"
    else printf '%s\n' "$GH_STATE_JSON"; fi ;;
  "api graphql "*)
    # The newest body / title / comment edit, as gh prints it after its own --jq. GH_GRAPHQL_FAIL: gh answered nothing.
    [[ -n "${GH_GRAPHQL_FAIL:-}" ]] && exit 1
    printf '%s\n' "${GH_LAST_REAL:-}" ;;
  *) echo "stub gh: unexpected call: $*" >&2; exit 1 ;;
esac
STUB
chmod +x "$TMPD/stub/gh"
dispatch() {  # <issue updatedAt> <last body/title/comment edit> [GH_GRAPHQL_FAIL] -> OUT, RC
  local state
  state='{"state":"OPEN","title":"[#'$DISP_ISS'] fixture","labels":[{"name":"worker:local"}],"assignees":[],"updatedAt":"'$1'"}'
  GH_LOG="$TMPD/dgh.log"; : > "$GH_LOG"
  OUT=$(HOME="$DH" VELO_STATE="$TMPD/dstate" VELO_CHECK_CODE_SKILL="$SKILL" PATH="$TMPD/stub:$PATH" \
        GH_LOG="$GH_LOG" GH_STATE_JSON="$state" GH_LAST_REAL="$2" GH_GRAPHQL_FAIL="${3:-}" \
        bash "$BIN/velo-dispatch" "$DISP_ISS" "$BRIEF" --dry-run 2>&1); RC=$?
}
drift_said()   { [[ "$OUT" == *"ISSUE MOVED AFTER REVIEW"* ]]; }
screen_passed() { [[ "$OUT" == *"reviewed by tester at $REVIEWED_AT; issue unchanged since"* ]]; }

dispatch "2026-10-11T06:00:00Z" ""
if screen_passed && [[ $(grep -c 'api graphql' "$TMPD/dgh.log") -eq 0 ]]; then ok "an issue not touched since review passes without the extra read"
else fail "an untouched issue did not pass the drift screen cleanly: $OUT"; fi

dispatch "2026-10-12T09:00:00Z" "2026-10-01T00:00:00Z"
if screen_passed && ! drift_said && [[ "$OUT" == *"label/assignee change only"* ]]; then ok "an updatedAt moved by a label or assignee change only is not drift"
else fail "a label/assignee-only change tripped the drift screen: $OUT"; fi

dispatch "2026-10-12T09:00:00Z" "2026-10-12T08:59:00Z"
if drift_said && [[ $RC -ne 0 ]] && ! screen_passed; then ok "a body, title or comment edit after review still refuses the dispatch"
else fail "a real edit after review was not refused (rc=$RC): $OUT"; fi

dispatch "2026-10-12T09:00:00Z" "" fail
if [[ $RC -ne 0 ]] && ! screen_passed && ! drift_said && [[ "$OUT" == *"could not be read"* ]]; then ok "an unreadable edit history fails closed"
else fail "an unreadable edit history did not fail closed (rc=$RC): $OUT"; fi

# ═════════════════════════════════════════════════════════════════════════════
# Mutation proofs of the wrapper behaviours
# ═════════════════════════════════════════════════════════════════════════════
echo "mutation proofs"
mutate_run() {   # <anchor> <replacement> -> $TMPD/mut/velo-gate-run
  mkdir -p "$TMPD/mut"
  python3 - "$RUN_REAL" "$TMPD/mut/velo-gate-run" "$@" <<'PY'
import sys
src, dst, *pairs = sys.argv[1:]
assert len(pairs) % 2 == 0, "mutation anchors come as (anchor, replacement) pairs"
t = open(src).read()
for old, new in zip(pairs[0::2], pairs[1::2]):
    assert t.count(old) == 1, f"mutation anchor must occur exactly once, found {t.count(old)}: {old!r}"
    t = t.replace(old, new, 1)
open(dst, "w").write(t)
PY
}
prove_run() {   # <label> <scenario> <anchor> <replacement>
  local label="$1" fn="$2" red; shift 2
  if ! mutate_run "$@"; then fail "MUTATION-PROOF $label: anchor not found — did the script change shape?"; return; fi
  RUN_UNDER_TEST="$TMPD/mut/velo-gate-run"; SC_FAILS=""; "$fn"; red="$SC_FAILS"
  RUN_UNDER_TEST="$RUN_REAL"; SC_FAILS=""; "$fn"
  if [[ -n "$red" && -z "$SC_FAILS" ]]; then
    ok "MUTATION-PROOF $label: red with the behaviour removed ($red ), green restored"
  elif [[ -z "$red" ]]; then
    fail "MUTATION-PROOF $label: stayed GREEN with the behaviour removed — $fn does not pin it"
  else
    fail "MUTATION-PROOF $label: the real script is red too:$SC_FAILS"
  fi
}

prove_run "a spec.log with no report is a failed leg" sc_s_failed_leg_is_loud \
  "if ! grep -q '^# /check-spec' \"\$SPEC_LOG\"; then" 'if false; then'
prove_run "--only is handed to velo-pr-gate" sc_s_only_reruns_the_one_leg \
  '${ONLY:+--only "$ONLY"} ' ''
prove_run "timestamped log lines are dropped from the curated report" sc_c_curated_inputs \
  '!~ /^20[0-9][0-9]-[0-9][0-9]-[0-9][0-9]/' '!~ /^NEVER-MATCHES/'
prove_run "the finish command names the curated files" sc_c_curated_inputs \
  '    echo "  curated     $finish$curated"' '    :'

echo
[[ $FAILED -eq 0 ]] && echo "all check-spec leg checks passed" || echo "FAILURES"
exit $FAILED
