#!/usr/bin/env bash
# FOV-3290: LWD_PROVIDER is a file name under {pi,claude}-providers/, never a path.
# The claude wrapper *sources* claude-providers/$LWD_PROVIDER.sh, so a '../' name ran any .sh file.
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir -p "$T/ws" "$T/logs" "$T/r"
# a copy without .env: the host's .env pins real agent binaries (OMP_BIN=...) over the fakes below
cp -r "$REPO/bin" "$REPO/claude" "$REPO/pi" "$REPO/pi-providers" "$REPO/claude-providers" "$T/r/"
printf 'echo SOURCED-EVIL\n' > "$T/evil.sh"; cp "$T/evil.sh" "$T/evil.yml"
printf '#!/bin/sh\necho AGENT-RAN\n' > "$T/agent"; chmod +x "$T/agent"
fails=0
run() {  # wrapper provider -> output
  (cd "$T/ws" && env -i HOME="$HOME" PATH="/usr/bin:/bin" LOG_DIR="$T/logs" LWD_TASK_SETTINGS=0 \
     CLAUDE_BIN="$T/agent" PI_BIN="$T/agent" OMP_BIN="$T/agent" LWD_PI_VARIANT=omp \
     LWD_PROVIDER="$2" "$T/r/$1" 2>&1)
}
expect() {  # name want-regex output
  if printf '%s' "$3" | grep -qE "$2" && ! printf '%s' "$3" | grep -q SOURCED-EVIL; then echo "ok   $1"
  else echo "FAIL $1: $3"; fails=$((fails + 1)); fi
}
evil="../../../../../../../..$T/evil"
expect "claude refuses a path"  'not a provider name' "$(run claude "$evil")"
expect "pi refuses a path"      'not a provider name' "$(run pi "$evil")"
expect "claude: uppercase"      'not a provider name' "$(run claude Bad)"
expect "claude: anthropic runs" 'AGENT-RAN'           "$(run claude anthropic)"
expect "pi: a real overlay runs" 'AGENT-RAN'          "$(run pi deepseek)"
[ "$fails" = 0 ] && echo "ALL PASS" || { echo "$fails failed"; exit 1; }
