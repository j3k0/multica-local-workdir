#!/bin/bash
# multica-daemon must not hand any LWD_GATE_* knob to the daemon process: agent
# runs inherit the daemon's env as "ambient", which beats the live .env, so a
# baked-in knob outlives its .env line until the next restart (FOV-2098: the
# fixed unset list missed LWD_GATE_ENFORCE_EXCEPT, Secretary stayed in warn).
# Run: bash test/daemon-env.test.sh
exec </dev/null
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fails=0
ok()   { printf 'ok   %s\n' "$1"; }
fail() { printf 'FAIL %s: %s\n' "$1" "${2:-}"; fails=$((fails+1)); }

mkdir -p "$T/repo"
cp "$REPO/multica-daemon" "$T/repo/"
# stub CLI: dumps argv and env instead of starting a daemon
printf '#!/bin/bash\necho "ARGV:$*"\nenv\n' > "$T/stub"; chmod +x "$T/stub"
cat > "$T/repo/.env" <<EOF
MULTICA_BIN=$T/stub
LWD_GATE_MODE=enforce
LWD_GATE_ENFORCE_EXCEPT=Secretary
LWD_GATE_RELEASE_AGENTS=TRIDRelease
LWD_GATE_SOME_FUTURE_KNOB=x
LWD_EFFORT=high
EOF

out=$(env -i PATH=/usr/bin:/bin HOME="$T" LWD_GATE_AGENTS=Gaia LWD_GATE_DONE_AGENTS=secretary \
      bash "$T/repo/multica-daemon" start --foreground 2>&1)
echo "$out" | grep -qxF "ARGV:daemon start --foreground" && ok "execs the CLI with daemon + args" || fail "argv" "$out"
left=$(echo "$out" | grep '^LWD_GATE_' || true)
[ -z "$left" ] && ok "no LWD_GATE_* (from .env or ambient) reaches the daemon" || fail "gate knobs leaked" "$left"
echo "$out" | grep -qxF "LWD_EFFORT=high" && ok "other .env values still exported" || fail "other env" "$out"
echo "$out" | grep -qxF "MULTICA_PI_PATH=$T/repo/pi" && ok "wrapper paths exported" || fail "wrapper paths" "$out"

[ "$fails" -eq 0 ] && echo "ALL PASS" || echo "$fails FAILURES"
exit "$fails"
