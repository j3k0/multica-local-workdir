#!/usr/bin/env bash
# FOV-3148: the wrappers give each agent session $AGENT_SCRATCH=$HOME/tmp/<pi-|task-><id> and hold a
# shared lock on it for the whole run; anything odd turns scratch off but never stops the run.
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir -p "$T/ws" "$T/logs" "$T/r" "$T/h"
# a copy without .env: the host's .env pins real agent binaries over the fakes below
cp -r "$REPO/bin" "$REPO/claude" "$REPO/pi" "$REPO/opencode" "$REPO/agent-scratch.sh" "$REPO/pi-providers" "$REPO/claude-providers" "$T/r/"
# fake agent: where is scratch, and is it locked while we run?
cat > "$T/agent" <<'EOF'
#!/bin/bash
echo "AGENT-RAN scratch=${AGENT_SCRATCH:-none}"
if [ -n "${AGENT_SCRATCH:-}" ]; then
  l="$(dirname "$AGENT_SCRATCH")/.locks/$(basename "$AGENT_SCRATCH").lock"
  flock -xn "$l" true && echo "UNLOCKED" || echo "LOCKED"
  stat -c 'mode=%a' "$AGENT_SCRATCH"; [ -f "$AGENT_SCRATCH/.last-run" ] && echo "last-run=yes"
fi
EOF
chmod +x "$T/agent"
fails=0
run() {  # wrapper extra-env... -> output
  local w="$1"; shift
  (cd "$T/ws" && env -i HOME="$T/h" PATH="/usr/bin:/bin" LOG_DIR="$T/logs" LWD_TASK_SETTINGS=0 \
     CLAUDE_BIN="$T/agent" PI_BIN="$T/agent" OMP_BIN="$T/agent" OPENCODE_BIN="$T/agent" LWD_PI_VARIANT=omp \
     "$@" "$T/r/$w" 2>&1)
}
expect() {  # name want-regex output
  if printf '%s' "$3" | grep -qE "$2"; then echo "ok   $1"; else echo "FAIL $1: $3"; fails=$((fails + 1)); fi
}
H="$T/h/tmp"
o=$(run pi MULTICA_TASK_ID=t1 PI_SESSION_ID=sess-1)
expect "pi: session dir"          "scratch=$H/pi-sess-1"   "$o"
expect "pi: locked during run"    'LOCKED'                 "$o"
expect "pi: mode 700"             'mode=700'               "$o"
expect "pi: .last-run"            'last-run=yes'           "$o"
expect "pi: unlocked after run"   'free'  "$(flock -xn "$H/.locks/pi-sess-1.lock" true && echo free)"
expect "pi: no session -> task"   "scratch=$H/task-t2"     "$(run pi MULTICA_TASK_ID=t2)"
expect "claude: task dir"         "scratch=$H/task-t3"     "$(run claude MULTICA_TASK_ID=t3)"
expect "opencode: task dir"       "scratch=$H/task-t4"     "$(run opencode MULTICA_TASK_ID=t4)"
expect "no task id: no scratch"   'AGENT-RAN scratch=none' "$(run pi PI_SESSION_ID=x)"
expect "bad id: runs, no scratch" 'AGENT-RAN scratch=none' "$(run pi MULTICA_TASK_ID=t5 PI_SESSION_ID=../../etc)"
[ ! -e "$T/etc" ] && echo "ok   bad id: nothing created" || { echo "FAIL bad id created a dir"; fails=$((fails + 1)); }
mkdir "$T/victim"; ln -s "$T/victim" "$H/pi-link"
expect "symlink dir: refused"     'AGENT-RAN scratch=none' "$(run pi MULTICA_TASK_ID=t6 PI_SESSION_ID=link)"
[ -z "$(ls -A "$T/victim")" ] && echo "ok   symlink target untouched" || { echo "FAIL symlink target written"; fails=$((fails + 1)); }
mv "$H" "$T/realtmp"; ln -s "$T/realtmp" "$H"
expect "symlinked ~/tmp: refused" 'AGENT-RAN scratch=none' "$(run pi MULTICA_TASK_ID=t7 PI_SESSION_ID=s7)"
expect "refusals are logged"      'off: .*symlink'         "$(cat "$T/logs/agent-scratch.log")"
[ "$fails" = 0 ] && echo "ALL PASS" || { echo "$fails failed"; exit 1; }
