#!/bin/bash
# velo-pr-gate stops what it launched on TERM, INT and HUP (velo-task cancel reaches this script while
# --wait holds it; before this, the detached runners kept running). The stop block is extracted verbatim
# and run in its own bash process beside fake runners: `sh -c '... codex review'` with a sleep child, as
# the real launch forks Codex under an sh. Each behaviour is mutation-proofed: remove it, the case goes red.
. "$(dirname "${BASH_SOURCE[0]}")/test-timeouts.sh"
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PRGATE="$(cd "$HERE/.." && pwd)/bin/velo-pr-gate"
FAILED=0
TMPD=$(mktemp -d); trap 'pkill -f "$TMPD" 2>/dev/null; rm -rf "$TMPD"' EXIT
ok()   { echo "  ok   $1"; }
fail() { echo "  FAIL $1"; FAILED=1; }

BLOCK=$(sed -n '/^# >>> velo-pr-gate-stop/,/^# <<< velo-pr-gate-stop/p' "$PRGATE")
[[ -n "$BLOCK" ]] || { echo "  FAIL could not extract the stop block from velo-pr-gate — deleted or renamed."; exit 1; }

# run_case <block> <runner-kind> <signal>: prints "rc|runner-sh-alive|runner-child-alive|non-runner-alive"
run_case() {
  local block="$1" kind="$2" sig="$3" tag="$RANDOM" d pid i rc runner
  d="$TMPD/c.$tag"; mkdir -p "$d/gate"
  case "$kind" in
    plain)   runner="sh -c 'sleep 1000$tag; : codex review # $d' >/dev/null 2>&1 &" ;;
    ignores) runner="sh -c 'trap \"\" TERM; sleep 1000$tag; : codex review # $d' >/dev/null 2>&1 &" ;;
  esac
  cat > "$d/run.sh" <<SH
warn() { :; }
die()  { echo "\$1" >&2; exit 1; }
GATE_DIR="$d/gate"
export VELO_GATE_STOP_GRACE=1
$block
$runner
echo \$! > "\$GATE_DIR/code.log.pid"
sh -c 'sleep 2000$tag; : other $d' >/dev/null 2>&1 &
echo \$! > "\$GATE_DIR/spec.log.pid"
echo ready > "$d/ready"
wait
SH
  set -m; bash "$d/run.sh" >/dev/null 2>&1 & pid=$!; set +m
  for i in $(seq 1 100); do [[ -e "$d/ready" ]] && break; sleep 0.1; done
  sleep 0.3
  kill -"$sig" "$pid"; wait "$pid" 2>/dev/null; rc=$?
  local r c o
  r=$(pgrep -f "codex review # $d" | wc -l | tr -d ' ')
  c=$(pgrep -f "^sleep 1000$tag$" | wc -l | tr -d ' ')
  o=$(pgrep -f "other $d" | wc -l | tr -d ' ')
  pkill -f "1000$tag|2000$tag" 2>/dev/null
  echo "$rc|$r|$c|$o"
}

check() {   # <label> <block> <kind> <signal> <expected "rc|runner|child|spec-sh">
  local got; got=$(run_case "$2" "$3" "$4")
  [[ "$got" == "$5" ]] && ok "$1" || fail "$1: got '$got', wanted '$5'"
}
red() {   # <label> <block> <kind> <signal> <must-differ-from>
  local got; got=$(run_case "$2" "$3" "$4")
  [[ "$got" != "$5" ]] && ok "MUTATION-PROOF $1 (red: $got)" || fail "MUTATION-PROOF $1 stayed GREEN with the behaviour removed"
}
mut() { local f="$1" t="$2"; local out; out=$(python3 -c "import sys;b=sys.stdin.read();f,t=sys.argv[1:3];assert f in b,'anchor not found';print(b.replace(f,t,1),end='')" "$f" "$t" <<<"$BLOCK") || { echo "$out"; return 1; }; printf '%s' "$out"; }

# plain runner + its sleep child stopped, the unrelated process in spec.log.pid ('sh -c sleep ... other' is not a gate runner) left alone.
check "TERM stops the recorded runner and its child, exits 143, leaves a non-runner alone" "$BLOCK" plain TERM "143|0|0|1"
check "INT exits 130" "$BLOCK" plain INT "130|0|0|1"
check "HUP exits 129" "$BLOCK" plain HUP "129|0|0|1"
check "a runner that ignores TERM is KILLed after the grace" "$BLOCK" ignores TERM "143|0|0|1"

red "TERM is trapped" "$(mut "trap 'prg_on_signal TERM 143' TERM" ':')" plain TERM "143|0|0|1"
red "a runner's children are stopped with it" "$(mut 'for c in $(pgrep -P "$1" 2>/dev/null); do prg_add_tree "$c"; done' ':')" plain TERM "143|0|0|1"
red "only a gate runner is stopped" "$(mut '    if prg_is_runner "$cmd"; then' '    if true; then')" plain TERM "143|0|0|1"
red "a TERM-ignoring runner is KILLed" "$(mut 'kill -KILL "$pid" 2>/dev/null' ':')" ignores TERM "143|0|0|1"
red "INT exits 130" "$(mut "trap 'prg_on_signal INT 130' INT" "trap 'prg_on_signal INT 143' INT")" plain INT "130|0|0|1"

exit $FAILED
