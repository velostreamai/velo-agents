#!/bin/bash
# velo-site-digest, velo-zg, velo-socket-monitor and the blast-radius turn cap: the machine-side helpers dispatch relies on.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BIN="$(cd "$HERE/.." && pwd)/bin"
FAILED=0
ok()   { printf '  ok   %s\n' "$1"; }
fail() { printf '  FAIL %s\n' "$1"; FAILED=1; }
check() { if [[ "$2" == "$3" ]]; then ok "$1"; else fail "$1 (got '$2', want '$3')"; fi; }
has() { if [[ "$2" == *"$3"* ]]; then ok "$1"; else fail "$1 (missing '$3')"; fi; }
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT

echo "velo-zg: refuses loudly, never builds an index, never queries another tree"
"$BIN/velo-zg" >/dev/null 2>&1; check "no args -> usage exit 2" "$?" 2
"$BIN/velo-zg" "$T/nope" q >/dev/null 2>&1; check "non-directory -> exit 2" "$?" 2
mkdir -p "$T/plain"; "$BIN/velo-zg" "$T/plain" q >/dev/null 2>&1; check "directory without .git -> exit 2" "$?" 2
mkdir -p "$T/wt" "$T/fakebin"; : >"$T/wt/.git"
printf '#!/bin/bash\npwd -P\necho "args:$*"\n' >"$T/fakebin/zg"; chmod +x "$T/fakebin/zg"
for flag in --index --server --install --uninstall --config --auth; do
  PATH="$T/fakebin:$PATH" "$BIN/velo-zg" "$T/wt" $flag >/dev/null 2>&1; check "management flag $flag refused" "$?" 2
done
OUT=$(PATH="$T/fakebin:$PATH" "$BIN/velo-zg" "$T/wt" "where is it" 2>&1); RC=$?
check "valid call exits 0" "$RC" 0
has "zg runs inside the worktree" "$OUT" "$(cd "$T/wt" && pwd -P)"
has "arguments pass through" "$OUT" "args:where is it"

echo "velo-socket-monitor: one CSV row per interval, WARN on threshold"
mkdir -p "$T/home"
HOME="$T/home" "$BIN/velo-socket-monitor" 1 >/dev/null 2>&1 & MP=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do [[ -s "$T/home/.agents/state/socket-monitor.csv" && $(wc -l <"$T/home/.agents/state/socket-monitor.csv") -ge 2 ]] && break; sleep 1; done
kill "$MP" 2>/dev/null; wait "$MP" 2>/dev/null
CSV="$T/home/.agents/state/socket-monitor.csv"
check "header written" "$(head -1 "$CSV")" "utc,uptime_days,time_wait,established,last_ack_fin_wait"
ROW=$(sed -n 2p "$CSV")
if [[ "$ROW" =~ ^[0-9T:Z-]+,[0-9]+,[0-9]+,[0-9]+,[0-9]+$ ]]; then ok "sample row is well formed"; else fail "sample row malformed: '$ROW'"; fi

echo "velo-site-digest: resolves anchors and the signature map via ast-grep"
R="$T/repo"; mkdir -p "$R/src"
cat >"$R/src/lib.rs" <<'RS'
pub struct Thing { pub a: u32 }
pub fn target_fn(x: u32) -> u32 {
    x + 1
}
fn other() {}
RS
cat >"$T/spec.json" <<'J'
{"anchors":[{"file":"src/lib.rs","symbol":"fn target_fn"},{"file":"src/lib.rs","symbol":"fn missing_fn"}],
 "blast_radius":{"files":["src/lib.rs","src/not_yet_created.rs","README.md"]}}
J
OUT=$(python3 "$BIN/velo-site-digest" "$R" "$T/spec.json" 2>&1); RC=$?
check "exit 0" "$RC" 0
has "digest header" "$OUT" "## SITE DIGEST"
has "anchor body resolved" "$OUT" "x + 1"
has "anchor carries its line" "$OUT" "src/lib.rs:2"
has "unresolved anchor is printed, not dropped" "$OUT" "not resolved: no \`fn missing_fn\` found"
has "signature map lists the fn" "$OUT" "L5:"
has "signature map lists the struct" "$OUT" "pub struct Thing"
if [[ "$OUT" == *not_yet_created* || "$OUT" == *README* ]]; then fail "absent / non-rust files must be skipped"; else ok "absent and non-rust files skipped"; fi
echo '{}' >"$T/empty.json"
check "empty sidecar -> empty output" "$(python3 "$BIN/velo-site-digest" "$R" "$T/empty.json")" ""
python3 - "$R" "$T/big.json" <<'PY'
import sys
r, out = sys.argv[1], sys.argv[2]
body = "\n".join(f"    let v{i} = {i};" for i in range(120))
open(f"{r}/src/big.rs", "w").write(f"pub fn huge() {{\n{body}\n}}\n")
open(out, "w").write('{"anchors":[{"file":"src/big.rs","symbol":"fn huge"}]}')
PY
OUT=$(python3 "$BIN/velo-site-digest" "$R" "$T/big.json" 2>&1)
has "long body is truncated with a note" "$OUT" "truncated; read the file for the rest"

echo "velo-dispatch turn cap scales with the declared blast radius"
BLK="$T/cap.sh"
sed -n '/^if \[\[ -z "\${VELO_MAX_TURNS:-}" && -f "\$SPEC" \]\]; then/,/^\[\[ -n "\${VELO_MAX_TURNS:-}" \]\] && MAX_TURNS=/p' "$BIN/velo-dispatch" >"$BLK"
check "cap block extracted" "$([[ -s "$BLK" ]] && echo yes)" yes
cap() {  # <nfiles> [VELO_MAX_TURNS] -> resulting MAX_TURNS
  python3 -c 'import json,sys; json.dump({"blast_radius":{"files":["f%d.rs"%i for i in range(int(sys.argv[1]))]}}, open(sys.argv[2],"w"))' "$1" "$T/cap.json"
  ( MAX_TURNS=250; SPEC="$T/cap.json"; ok() { :; }; [[ -n "${2:-}" ]] && VELO_MAX_TURNS="$2"; source "$BLK"; echo "$MAX_TURNS" )
}
check "4 files keep 250" "$(cap 4)" 250
check "5 files -> 350" "$(cap 5)" 350
check "7 files -> 350" "$(cap 7)" 350
check "8 files -> 450" "$(cap 8)" 450
check "VELO_MAX_TURNS wins" "$(cap 8 99)" 99

[[ $FAILED -eq 0 ]] && echo "PASS" || { echo "FAILED"; exit 1; }
