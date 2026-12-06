#!/bin/bash
# Claude Code names its session id CLAUDE_CODE_SESSION_ID. velo-task's session_id() must use it, or every session shares one machine-wide
# token and one session's in-flight job blocks every other session's Stop guard.
HERE="$(cd "$(dirname "$0")" && pwd)"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
FAIL=0
check() { if [[ "$2" == "$3" ]]; then echo "  ok   $1"; else echo "  FAIL $1: got '$2', want '$3'"; FAIL=1; fi; }
sid() { env -u CLAUDE_SESSION_ID -u CLAUDE_CODE_SESSION_ID HOME="$T" VELO_TASK_HOME="$T/vt" "$@" /bin/bash -c ". '$HERE/../bin/velo-task-lib.sh' && session_id"; }

check "CLAUDE_CODE_SESSION_ID is the session"          "$(sid CLAUDE_CODE_SESSION_ID=d211c678-328f-4b53-b33d-49094710fd06)" "d211c678-328f-4b53-b33d-49094710fd06"
check "CLAUDE_SESSION_ID wins when both are set"       "$(sid CLAUDE_SESSION_ID=explicit CLAUDE_CODE_SESSION_ID=from-claude)" "explicit"
A=$(sid CLAUDE_CODE_SESSION_ID=session-a); B=$(sid CLAUDE_CODE_SESSION_ID=session-b)
check "two sessions get two different ids"             "$([[ "$A" != "$B" ]] && echo different)" "different"
F1=$(sid); F2=$(sid)
check "no id at all: the kept token, stable"           "$([[ "$F1" =~ ^[0-9a-f]{16}$ && "$F1" == "$F2" ]] && echo token)" "token"
[[ $FAIL -eq 0 ]] || { echo "FAILED"; exit 1; }
echo "PASSED"
