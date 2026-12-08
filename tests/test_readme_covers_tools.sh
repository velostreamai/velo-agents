#!/bin/bash
# Every tool in bin/ must be named in README.md. The README listed Flash-Next as the worker model and omitted seven tools for weeks
# because nothing checked it. A new tool now fails here until the README says what it is.
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$HERE/.."
FAIL=0
n=0
while IFS= read -r f; do
  n=$((n + 1))
  b=${f##*/}
  if grep -qF -- "$b" "$ROOT/README.md"; then :; else echo "  FAIL bin/$b is not named in README.md"; FAIL=1; fi
done < <(git -C "$ROOT" ls-files bin)
[[ $n -gt 20 ]] || { echo "  FAIL only $n files under bin/: the listing is broken"; FAIL=1; }
[[ $FAIL -eq 0 ]] || { echo "FAILED"; exit 1; }
echo "  ok   all $n files under bin/ are named in README.md"
echo "PASSED"
