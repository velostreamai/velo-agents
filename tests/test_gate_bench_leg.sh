#!/bin/bash
# A hot-path PR cannot pass the gate without bench evidence in its body.
#
# #3311 added a per-row SUM screen that cost +13.9% on the hot path and was caught only by a human.
# velo-gate now plans a `bench` leg when the diff touches src/velostream/sql/execution/ or
# src/velostream/datasource/, and --pass refuses until the PR body holds a `## Bench` table with a row
# for 10 and for 100 rows-per-record and an `instructions` column. Only a named-approver waiver
# (--waive bench=...) stands in for it. Every proof is run against a mutated COPY of bin/ and must go red.
. "$(dirname "${BASH_SOURCE[0]}")/test-timeouts.sh"

set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BIN="$(cd "$HERE/.." && pwd)/bin"
FAILED=0
ok()   { printf '  ok   %s\n' "$1"; }
fail() { printf '  FAIL %s\n' "$1"; FAILED=1; }

echo "a hot-path PR needs bench evidence"

TMPD=$(mktemp -d); trap 'rm -rf "$TMPD"' EXIT
mkdir -p "$TMPD/bin" "$TMPD/tmp"
export TMPDIR="$TMPD/tmp" VELO_STATE="$TMPD/state" PATH="$TMPD/bin:$PATH"
PR=913247
HEAD_SHA="3333333333333333333333333333333333333333"; H9="${HEAD_SHA:0:9}"
export STUB_COMMENTS_JSON="$TMPD/comments.json" STUB_META="$TMPD/meta.json" STUB_EDITS="$TMPD/edits.txt" STUB_DIFF="$TMPD/pr.diff"
: > "$STUB_DIFF"

cat > "$TMPD/bin/gh" <<'STUB'
#!/bin/bash
jqexpr() { local prev="" a; for a in "$@"; do [[ "$prev" == "--jq" ]] && { printf '%s' "$a"; return; }; prev="$a"; done; }
case "$1 $2" in
  "pr view")
    case "$*" in
      *"--json comments"*) jq -r "$(jqexpr "$@")" <<<"{\"comments\": $(cat "$STUB_COMMENTS_JSON")}"; exit $? ;;
      *"--json headRefOid,labels"*) cat "$STUB_META"; exit 0 ;;
    esac ;;
  "pr diff") [[ -n "${STUB_DIFF_FAIL:-}" ]] && exit 1; cat "$STUB_DIFF"; exit 0 ;;
  "pr edit") printf '%s\n' "$*" >> "$STUB_EDITS"; exit 0 ;;
esac
exit 0
STUB
chmod +x "$TMPD/bin/gh"

set_pr() {   # <files json> <body>
  jq -nc --arg head "$HEAD_SHA" --argjson files "$1" --arg body "$2" \
    '{headRefOid:$head, labels:[], files:$files, state:"OPEN", title:"a change", body:$body}' > "$STUB_META"
}
set_comments() { local json='[]' b; for b in "$@"; do json=$(jq -c --arg b "$b" '. + [{body:$b, authorAssociation:"OWNER"}]' <<<"$json"); done; printf '%s\n' "$json" > "$STUB_COMMENTS_JSON"; }
gate_comment() { printf 'gate: %s @ %s\n\n## report\n**Verdict:** approve\n' "$1" "$2"; }
waiver() { printf 'gate-waived: %s @ %s\nApproved by: %s\nReason: x\n' "$1" "$2" "$3"; }
has() { grep -qF -- "$2" "$1" 2>/dev/null; }
run_gate() {   # <velo-gate bin> <mode>
  rm -f "$STUB_EDITS"; OUT=$(bash "$1" "$PR" "$2" 2>&1); RC=$?; printf '%s\n' "$OUT" > "$TMPD/gate.out"
}

HOT='[{"path":"src/velostream/sql/execution/processors/select.rs"},{"path":"tests/unit/a.rs"}]'
COLD='[{"path":"src/velostream/serialization/json.rs"},{"path":"tests/unit/a.rs"}]'
DOCS='[{"path":"docs/a.md"}]'
GOOD=$'Summary\n\n## Bench\n\n| rows/record | instructions | delta |\n|---|---|---|\n| 10 | 1200 | +0.1% |\n| 100 | 9800 | -0.2% |\n\n## Notes\nx\n'
NO_SECTION=$'Summary only, no evidence.\n'
NO_ROW100=$'## Bench\n\n| rows/record | instructions |\n|---|---|\n| 10 | 1200 |\n'
NO_ROW10=$'## Bench\n\n| rows/record | instructions |\n|---|---|\n| 100 | 9800 |\n'
NO_COL=$'## Bench\n\n| rows/record | ns/op |\n|---|---|\n| 10 | 1200 |\n| 100 | 9800 |\n'
NO_TABLE=$'## Bench\n\nIt is fast, trust me. 10 and 100 instructions.\n'
FULL=("$(gate_comment code-review "$H9")" "$(gate_comment check-code "$H9")")

# The suite's checks, run against a bin dir ($1): prints one FAILED: line per violated expectation.
checks() {
  local B="$1/velo-gate"
  set_pr "$HOT" "$GOOD"; set_comments
  run_gate "$B" --plan
  has "$TMPD/gate.out" "- bench" || echo "FAILED: plan lacks bench for a hot-path diff"
  set_pr '[{"path":"src/velostream/datasource/file/reader.rs"}]' "$GOOD"; run_gate "$B" --plan
  has "$TMPD/gate.out" "- bench" || echo "FAILED: plan lacks bench for a datasource diff"
  # per-file diff: comment-only does not plan bench; code and mixed do; an unreadable diff does
  local HF='[{"path":"src/velostream/datasource/iceberg/changelog/emit.rs"}]'
  set_pr "$HF" "$GOOD"
  mkdiff() { printf 'diff --git a/src/velostream/datasource/iceberg/changelog/emit.rs b/src/velostream/datasource/iceberg/changelog/emit.rs\nindex 1..2 100644\n--- a/src/velostream/datasource/iceberg/changelog/emit.rs\n+++ b/src/velostream/datasource/iceberg/changelog/emit.rs\n@@ -1,3 +1,3 @@\n context\n%s\n' "$1" > "$STUB_DIFF"; }
  mkdiff $'-/// old doc\n+/// new doc\n+\n+    // note'; run_gate "$B" --plan
  has "$TMPD/gate.out" "- bench" && echo "FAILED: comment-only change planned bench"
  mkdiff $'-let a = 1;\n+let a = 2;'; run_gate "$B" --plan
  has "$TMPD/gate.out" "- bench" || echo "FAILED: code change did not plan bench"
  mkdiff $'-/// old doc\n+/// new doc\n+let b = 3;'; run_gate "$B" --plan
  has "$TMPD/gate.out" "- bench" || echo "FAILED: mixed change did not plan bench"
  mkdiff $'+/// new doc'; STUB_DIFF_FAIL=1 run_gate "$B" --plan
  has "$TMPD/gate.out" "- bench" || echo "FAILED: unreadable diff did not plan bench"
  : > "$STUB_DIFF"
  set_pr "$COLD" "$GOOD"; run_gate "$B" --plan
  has "$TMPD/gate.out" "bench" && echo "FAILED: plan has bench for a non-hot-path diff"
  set_pr "$DOCS" "$GOOD"; run_gate "$B" --plan
  has "$TMPD/gate.out" "bench" && echo "FAILED: plan has bench for a docs-only diff"

  set_comments "${FULL[@]}"
  set_pr "$HOT" "$NO_SECTION"; run_gate "$B" --pass
  { [[ $RC -ne 0 ]] && has "$TMPD/gate.out" '## Bench' && [[ ! -e "$STUB_EDITS" ]]; } || echo "FAILED: --pass accepted (or did not name the missing section) a body with no ## Bench"
  set_pr "$HOT" "$NO_ROW100"; run_gate "$B" --pass
  { [[ $RC -ne 0 ]] && has "$TMPD/gate.out" '100 rows-per-record'; } || echo "FAILED: --pass accepted a section with no 100 row"
  set_pr "$HOT" "$NO_ROW10"; run_gate "$B" --pass
  { [[ $RC -ne 0 ]] && has "$TMPD/gate.out" 'for 10 rows-per-record'; } || echo "FAILED: --pass accepted a section with no 10 row"
  set_pr "$HOT" "$NO_COL"; run_gate "$B" --pass
  { [[ $RC -ne 0 ]] && has "$TMPD/gate.out" 'instructions'; } || echo "FAILED: --pass accepted a table with no instructions column"
  set_pr "$HOT" "$NO_TABLE"; run_gate "$B" --pass
  [[ $RC -ne 0 ]] || echo "FAILED: --pass accepted a Bench section with no table"
  set_pr "$HOT" "$GOOD"; run_gate "$B" --pass
  { [[ $RC -eq 0 ]] && has "$STUB_EDITS" "--add-label gate:passed"; } || echo "FAILED: --pass refused a complete bench section (rc=$RC): $(tr '\n' ' ' <"$TMPD/gate.out" | cut -c1-300)"
  set_pr "$COLD" "$NO_SECTION"; run_gate "$B" --pass
  [[ $RC -eq 0 ]] || echo "FAILED: a non-hot-path PR was refused for bench evidence"

  set_pr "$HOT" "$NO_SECTION"; set_comments "${FULL[@]}" "$(waiver bench "$H9" neil)"; run_gate "$B" --pass
  [[ $RC -eq 0 ]] || echo "FAILED: a named-approver waiver for bench was refused"
  set_comments "${FULL[@]}" "$(waiver bench "$H9" "")"; run_gate "$B" --pass
  [[ $RC -ne 0 ]] || echo "FAILED: a waiver with no approver stood in for bench"
  set_comments "${FULL[@]}" "$(waiver bench 2222222222 neil)"; run_gate "$B" --pass
  [[ $RC -ne 0 ]] || echo "FAILED: a waiver for an older head stood in for bench"
}

if out=$(checks "$BIN"); [[ -z "$out" ]]; then ok "plan, refusal, pass and waiver behave on the real velo-gate"
else fail "real velo-gate:"; printf '%s\n' "$out" | sed 's/^/        /'; fi

# Gate-finish must admit `bench` as a waivable name.
if grep -q '\^\[a-z0-9-\]+\$' "$BIN/velo-gate-finish" && ! grep -q 'check-code|check-spec' "$BIN/velo-gate-finish"; then ok "velo-gate-finish --waive admits the name bench"
else fail "velo-gate-finish restricts waivable gate names"; fi

# velo-pr-gate's plan listing shows the bench leg.
if grep -q "bench        -> not dispatched" "$BIN/velo-pr-gate"; then ok "velo-pr-gate --plan lists the bench leg"; else fail "velo-pr-gate --plan does not list bench"; fi

# --- mutation proofs: break one behaviour in a COPY of bin/, the checks must go red ------------
proof() {   # <label> <anchor> <replacement>
  local d="$TMPD/m$RANDOM" res
  mkdir -p "$d" && cp -Rp "$BIN/." "$d/" || { fail "MUTATION-PROOF $1: could not copy bin"; return; }
  if ! python3 -c "
import sys
p,a,r=sys.argv[1:4]
s=open(p).read()
assert s.count(a)==1,'anchor found %d times'%s.count(a)
open(p,'w').write(s.replace(a,r))" "$d/velo-gate" "$2" "$3"; then fail "MUTATION-PROOF $1: anchor problem"; return; fi
  res=$(checks "$d")
  if [[ -n "$res" ]]; then ok "MUTATION-PROOF $1 (red: $(head -1 <<<"$res" | cut -c1-90))"
  else fail "MUTATION-PROOF $1 stayed GREEN with the behaviour removed"; fi
}
proof "the plan includes bench for a hot-path diff" 'if [[ "$TOUCHES_HOT" -gt 0 ]]; then' 'if false; then'
proof "bench is not planned for other diffs" "BENCH_PATH_RE='^src/velostream/(sql/execution|datasource)/'" "BENCH_PATH_RE='^src/'"
proof "a comment-only change is not hot" '/^\/\// || l ~ /^\/\*/ || l ~ /^\*/) next' '/^$/) next'
proof "an unreadable diff keeps bench planned" 'then printf '"'"'%s\n'"'"' "$cands"; return 0; fi' 'then return 0; fi'
proof "--pass refuses a body with no ## Bench section" 'if (!sec) { print "a `## Bench` section"; exit }' 'if (!sec) { exit }'
proof "--pass refuses a table with no 10 row" 'if (!r10)   m = m' 'if (0)   m = m'
proof "--pass refuses a table with no 100 row" 'if (!r100)  m = m' 'if (0)  m = m'
proof "--pass refuses a table with no instructions column" 'if (!instr) m = m' 'if (0) m = m'
proof "a bench section with a table is required" 'if (!n) { print "a table under `## Bench`"; exit }' 'if (!n) { exit }'
proof "a named-approver waiver stands in for bench" '[[ "$rn" == "$gname" && -n "$rs" && "$HEAD" == "$rs"* ]] && have=1' ':'
proof "an incomplete body is never taken as evidence" '[[ -z "$why" ]] && have=1' 'have=1'

exit $FAILED
