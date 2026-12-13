#!/usr/bin/env bash
# Re-run the FOV-2242 failure-path checks with fake docker/multica binaries. Touches nothing live
# except read-only Hindsight GETs. Usage: hindsight/tests/fake-binaries.sh
set -u
H=$(cd "$(dirname "$0")/.." && pwd); T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
export XDG_STATE_HOME=$T/state; mkdir -p "$T/bin" "$XDG_STATE_HOME"; P="$T/bin:$PATH"
check() { if eval "$2"; then echo "PASS $1"; else echo "FAIL $1"; fi; }
printf '#!/bin/sh\necho "Error: No such container: hindsight" >&2; exit 1\n' > "$T/bin/docker"; chmod +x "$T/bin/docker"
check "alert fires when docker fails" 'PATH=$P "$H/openrouter-alert.sh" --dry-run | grep -q "^ALERT: Cannot read"'
check "refresh exits 1 when docker fails" '! PATH=$P "$H/daily-refresh.sh" >/dev/null'
printf '#!/bin/sh\necho "2026-10-24T17:14:56.9Z x 402 Payment Required'"'"' for url '"'"'https://openrouter.ai/api/v1/rerank"\n' > "$T/bin/docker"
printf '#!/bin/sh\necho "$@" >> %s/calls; [ "$2" = list ] && exit 1; echo "{}"\n' "$T" > "$T/bin/multica"; chmod +x "$T/bin/multica"
check "new 402 alerts" 'PATH=$P "$H/openrouter-alert.sh" --dry-run | grep -q "^ALERT: OpenRouter is refusing"'
check "failed list: no create, rc!=0" '! PATH=$P "$H/openrouter-alert.sh" >/dev/null 2>&1 && ! grep -q create "$T/calls"'
check "failed list: 402 not marked seen" '[ ! -f "$XDG_STATE_HOME/openrouter-alert/last-402" ]'
echo 2026-10-24T17:14:56.95Z > "$XDG_STATE_HOME/openrouter-alert/last-402"
check "already-alerted 402 (other fraction width) is ignored" 'PATH=$P "$H/openrouter-alert.sh" --dry-run | grep -q "^ok"'

# --- SACompliance conditions (FOV-2242) ---
reset() { rm -rf "$XDG_STATE_HOME" "$T/calls"; mkdir -p "$XDG_STATE_HOME"; }
printf '#!/bin/sh\necho "$@" >> %s/calls\ncase "$2" in list) echo "[]";; create) echo "{\\"id\\":\\"NEW1\\"}";; metadata) exit 1;; get) echo "{\\"status\\":\\"todo\\"}";; esac\n' "$T" > "$T/bin/multica"
printf '#!/bin/sh\necho "2026-10-24T17:14:56.9Z x 402 Payment Required'"'"' for url '"'"'https://openrouter.ai/api/v1/rerank"\n' > "$T/bin/docker"
reset
PATH=$P "$H/openrouter-alert.sh" >/dev/null 2>&1
check "metadata-set failure: exit path keeps open-credit id" '[ "$(cat "$XDG_STATE_HOME/openrouter-alert/open-credit")" = NEW1 ]'
rm -f "$XDG_STATE_HOME/openrouter-alert/last-402"   # simulate a fresh 402 on the next run
PATH=$P "$H/openrouter-alert.sh" >/dev/null 2>&1
check "metadata-set failure: next run creates no duplicate" '[ "$(grep -c "issue create" "$T/calls")" = 1 ]'
reset; printf '#!/bin/sh\necho "no daemon" >&2; exit 1\n' > "$T/bin/docker"
PATH=$P "$H/openrouter-alert.sh" >/dev/null 2>&1
check "unreadable logs: own title and key" 'grep -q "create --title OPS: Hindsight credit alert is blind" "$T/calls" && [ -f "$XDG_STATE_HOME/openrouter-alert/open-logs" ]'
reset; printf '#!/bin/sh\n: > /dev/null\n' > "$T/bin/docker"
printf '#!/bin/sh\necho "$@" > %s/curl-args; cat > %s/curl-stdin; printf 200\n' "$T" "$T" > "$T/bin/curl"; chmod +x "$T/bin/"*
OPENROUTER_MGMT_KEY=sk-or-FAKEKEYFORTEST PATH=$P "$H/openrouter-alert.sh" --dry-run >/dev/null 2>&1
check "management key not on curl command line" '! grep -q FAKEKEY "$T/curl-args" && grep -q FAKEKEY "$T/curl-stdin"'
rm -f "$T/bin/curl"
check "refresh exits 1 when the API is down" '! HINDSIGHT_API=http://127.0.0.1:9 PATH=$P "$H/daily-refresh.sh" >/dev/null 2>&1'
mkdir -p "$XDG_STATE_HOME/openrouter-alert"; echo 2026-10-24T17:14:56Z > "$XDG_STATE_HOME/openrouter-alert/last-402"
check "refresh skips within MIN_AGE of a 402" 'PATH=$P "$H/daily-refresh.sh" | grep -q "SKIP RUN: OpenRouter 402"'

# --- ema-route-check unreachability gate (FOV-3002a): restart grace, down-hard alert ---
RP="$T/rcbin:$P"
gracereset() { rm -rf "$XDG_STATE_HOME/hindsight-route-check" "$T/rcbin" "$T/rc-calls"; mkdir -p "$T/rcbin" "$XDG_STATE_HOME/hindsight-route-check"; }
gracereset
printf '#!/bin/sh\nexit 1\n' > "$T/rcbin/docker"; chmod +x "$T/rcbin/docker"
printf '#!/bin/sh\nprintf 000\n' > "$T/rcbin/curl"; chmod +x "$T/rcbin/curl"
mkdir -p "$XDG_STATE_HOME/ema-route-check"; echo blip > "$XDG_STATE_HOME/ema-route-check/probe-connectivity-failed-rt"
out=$(ALERT_KEY=rt PATH=$RP "$H/ema-route-check.sh" --dry-run 2>/dev/null)
check "down: first cycle silent, records down-since, clears the probe debounce file" \
  '[[ "$out" == *"staying quiet"* ]] && [[ "$out" != *"ALERT"* ]] && [[ -s "$XDG_STATE_HOME/hindsight-route-check/down-rt" ]] && [[ ! -e "$XDG_STATE_HOME/ema-route-check/probe-connectivity-failed-rt" ]]'
out=$(ALERT_KEY=rt PATH=$RP "$H/ema-route-check.sh" --dry-run 2>/dev/null)
check "down: second cycle within grace still silent" \
  '[[ "$out" == *"still unreachable since"* ]] && [[ "$out" != *"ALERT"* ]]'
echo 2026-10-24T10:00:00Z > "$XDG_STATE_HOME/hindsight-route-check/down-rt"
out=$(ALERT_KEY=rt PATH=$RP "$H/ema-route-check.sh" --dry-run 2>/dev/null)
check "down: grace over alerts as an outage, no routing noise" \
  '[[ "$out" == *"ALERT:"* && "$out" == *"Hindsight unreachable for"*"an outage, not a restart"* && "$out" != *"connection refused"* ]]'
export RC_CALLS="$T/rc-calls"
cat > "$T/rcbin/multica" <<'STUB'
#!/bin/bash
echo "$@" >> "$RC_CALLS"
case "$2" in
  list) echo "[]";;
  create) echo '{"id":"NEW1"}';;
  metadata) exit 0;;
  get) echo "{}";;
esac
f=$(printf '%s\n' "$*" | sed -n 's/.*--description-file \([^ ]*\).*/\1/p')
[[ -n "$f" ]] && cat "$f" >> "$RC_CALLS"
exit 0
STUB
chmod +x "$T/rcbin/multica"
ALERT_KEY=rt PATH=$RP "$H/ema-route-check.sh" >/dev/null 2>&1
check "down: grace over creates the outage issue: own title, key and description" \
  '[[ "$(grep -c "issue create" "$T/rc-calls")" = 1 ]] && grep -q "OPS: Hindsight down for" "$T/rc-calls" \
     && grep -q "rt-outage" "$T/rc-calls" && grep -q "unreachable for" "$T/rc-calls" \
     && ! grep -q "may be using hosted models" "$T/rc-calls"'
gracereset
printf '#!/bin/sh\nexit 1\n' > "$T/rcbin/docker"; chmod +x "$T/rcbin/docker"
printf '#!/bin/sh\nprintf 000\n' > "$T/rcbin/curl"; chmod +x "$T/rcbin/curl"
echo not-a-date > "$XDG_STATE_HOME/hindsight-route-check/down-rt"
out=$(ALERT_KEY=rt PATH=$RP "$H/ema-route-check.sh" --dry-run 2>/dev/null)
check "down: unparsable down-since restarts the grace clock" \
  '[[ "$out" == *"corrupt down-since record restarted"* && "$out" != *"ALERT"* \
     && "$(cat "$XDG_STATE_HOME/hindsight-route-check/down-rt")" =~ ^2[0-9][0-9][0-9]- ]]'
echo 2076-10-24T10:00:00Z > "$XDG_STATE_HOME/hindsight-route-check/down-rt"
out=$(ALERT_KEY=rt PATH=$RP "$H/ema-route-check.sh" --dry-run 2>/dev/null)
check "down: future-timestamped record restarts the clock too" \
  '[[ "$out" == *"corrupt down-since record restarted"* && "$out" != *"ALERT"* ]]'
out=$(ALERT_KEY='../../evil' PATH=$RP "$H/ema-route-check.sh" --dry-run 2>/dev/null); rc=$?
check "unsafe ALERT_KEY refuses to run" '[[ "$rc" -eq 1 && -z "$out" ]]' 
gracereset
echo 2026-10-24T10:00:00Z > "$XDG_STATE_HOME/hindsight-route-check/down-rt"
printf '#!/bin/sh\ncase "$1.$2" in\n  exec.*) case "$*" in *litellm-postgres*) echo agent-ema;; *"select 1"*) echo 1;; *"route-check-probe"*) echo 1;; *) echo "0 0";; esac;;\n  inspect.*) case "$*" in *"Config.Env"*) echo "HINDSIGHT_API_LLM_REQUEST_BANK_MODELS=agent-ema=qwen3.8-flash-next";; *) date -u -d "-5 min" +%FT%%TZ;; esac;;\n  logs.*) case "$3" in 60m) echo "bank_llm_routes: bank=agent-ema routed";; *) echo "bank_llm_routes: routing '"'"'agent-ema'"'"'";; esac;;\nesac\n' > "$T/rcbin/docker"; chmod +x "$T/rcbin/docker"
printf '#!/bin/sh\ncase "$*" in\n  *"-o /dev/null"*) :;;\n  */memories/recall*) :;;\n  *route-check-probe/config*) printf '"'"'{"config":{"enable_reranking":false,"retain_extraction_mode":"chunks","enable_observations":false,"enable_auto_consolidation":false}}'"'"';;\n  */config*) printf '"'"'{"config":{"enable_reranking":false,"retain_extraction_mode":"chunks","enable_observations":false,"enable_auto_consolidation":false}}'"'"';;\nesac\ncase "$*" in *'"'"'\\n%%{http_code}'"'"'*) printf '"'"'\\n200\\n'"'"';; *%%{http_code}*) printf '"'"'200\\n'"'"';; esac\n' > "$T/rcbin/curl"; chmod +x "$T/rcbin/curl"
out=$(ALERT_KEY=rt PATH=$RP "$H/ema-route-check.sh" --dry-run 2>/dev/null)
check "recovered: healthy run clears the down-since record" \
  '[[ "$out" == "ok (bank=agent-ema)" ]] && [[ ! -e "$XDG_STATE_HOME/hindsight-route-check/down-rt" ]]'
# --- startup-route cache (FOV-3194): docker log rotation drops the startup line ---
cp "$T/rcbin/docker" "$T/docker.ok"; sed -i 's/date -u -d "-5 min" [^;]*;;/echo 2026-11-25T17:45:30.9Z;;/' "$T/docker.ok"
sed "s/echo \"bank_llm_routes: routing [^;]*;;/:;;/" "$T/docker.ok" > "$T/docker.rotated"; chmod +x "$T/docker.ok" "$T/docker.rotated"
seen="$XDG_STATE_HOME/hindsight-route-check/routes-seen-rt"
cp "$T/docker.ok" "$T/rcbin/docker"; out=$(ALERT_KEY=rt PATH=$RP "$H/ema-route-check.sh" --dry-run 2>/dev/null)
check "startup route seen: recorded for this container start" \
  '[[ "$out" == "ok (bank=agent-ema)" && "$(cat "$seen")" == 2026-11-25T17:45:30.9Z ]]'
cp "$T/docker.rotated" "$T/rcbin/docker"; out=$(ALERT_KEY=rt PATH=$RP "$H/ema-route-check.sh" --dry-run 2>/dev/null)
check "startup line rotated away: same start already checked, no alert" '[[ "$out" == "ok (bank=agent-ema)" ]]'
echo 2026-11-20T00:00:00Z > "$seen"; out=$(ALERT_KEY=rt PATH=$RP "$H/ema-route-check.sh" --dry-run 2>/dev/null)
check "new container start without a startup route line still alerts" \
  '[[ "$out" == *"did not log a route for agent-ema"* ]]'

# --- corrupt down-since record that cannot be rewritten (FOV-3182): alert now, like no-state ---
gracereset
printf '#!/bin/sh\nexit 1\n' > "$T/rcbin/docker"; printf '#!/bin/sh\nprintf 000\n' > "$T/rcbin/curl"; chmod +x "$T/rcbin/"*
echo not-a-date > "$XDG_STATE_HOME/hindsight-route-check/down-rt"; chmod 444 "$XDG_STATE_HOME/hindsight-route-check/down-rt"
out=$(ALERT_KEY=rt PATH=$RP "$H/ema-route-check.sh" --dry-run 2>/dev/null)
check "down: unwritable corrupt record alerts at once (no silent grace)" \
  '[[ "$out" == *"ALERT:"* && "$out" == *"corrupt down-since record"*"cannot be rewritten"* && "$out" != *"staying quiet"* ]]'
cat > "$T/rcbin/multica" <<'STUB'
#!/bin/bash
echo "$@" >> "$RC_CALLS"
case "$2" in list) echo "[]";; create) echo '{"id":"NEW1"}';; esac
f=$(printf '%s\n' "$*" | sed -n 's/.*--description-file \([^ ]*\).*/\1/p'); [[ -n "$f" ]] && cat "$f" >> "$RC_CALLS"
exit 0
STUB
chmod +x "$T/rcbin/multica"
ALERT_KEY=rt PATH=$RP "$H/ema-route-check.sh" >/dev/null 2>&1
check "down: unwritable corrupt record opens the outage issue (no-state title, outage key)" \
  'grep -q "down-time record unwritable" "$T/rc-calls" && grep -q "rt-outage" "$T/rc-calls"'
chmod 644 "$XDG_STATE_HOME/hindsight-route-check/down-rt"

# --- tracing probe (FOV-3011): baseline timestamp, PATCH verification, connectivity debounce ---
# Hindsight up and the bank healthy; the probe's answers come from env vars:
#   PUT_CODE  PATCH_CODE  RECALL_CODE    HTTP codes (000 = no answer)
#   PCFG      probe bank config: "rerank mode obs autocons" (PATCH applies PATCH_SETS if 200)
#   PATCH_SETS config after a 200 PATCH; VERIFY_CODE  code of the re-read after the PATCH
#   ROWS      space-separated answers to successive llm_requests count reads ("ERR" = psql error)
#   TRACE_ENV extra container env line
export PT="$T/probe"
probereset() {
  rm -rf "$XDG_STATE_HOME" "$PT"; mkdir -p "$XDG_STATE_HOME" "$PT" "$T/rcbin"
  printf '%s' "${PCFG:-false chunks false false}" > "$PT/cfg"; printf '%s\n' ${ROWS:-1} > "$PT/rows"
}
cat > "$T/rcbin/docker" <<'STUB'
#!/bin/bash
echo "docker $*" >> "$PT/calls"
case "$1" in
  exec)
    case "$*" in
      *litellm-postgres*) echo agent-ema;;
      *"select 1"*) echo 1;;
      *clock_timestamp*) echo "2026-11-30 12:00:00.123456+00";;
      *route-check-probe*) r=$(head -1 "$PT/rows"); [[ $(wc -l < "$PT/rows") -gt 1 ]] && sed -i 1d "$PT/rows"
                           [[ "$r" == ERR ]] && { echo "psql: error: connection refused"; exit 2; }; echo "$r";;
      *) echo "0 0";;
    esac;;
  inspect) case "$*" in *Config.Env*) echo "HINDSIGHT_API_LLM_REQUEST_BANK_MODELS=agent-ema=qwen3.8-flash-next"; [[ -n "${TRACE_ENV:-}" ]] && echo "$TRACE_ENV";;
                        *) date -u -d "-5 min" +%FT%TZ;; esac;;
  logs) case "$3" in 60m) echo "bank_llm_routes: bank=agent-ema routed";; *) echo "bank_llm_routes: routing 'agent-ema'";; esac;;
esac
STUB
cat > "$T/rcbin/curl" <<'STUB'
#!/bin/bash
a="$*"; tail=$'\n'; [[ "$a" != *'\n%{http_code}'* ]] && tail=""
cfgjson() { read -r rr mm oo cc < "$PT/cfg"
  printf '{"config":{"enable_reranking":%s,"retain_extraction_mode":"%s","enable_observations":%s,"enable_auto_consolidation":%s}}' "$rr" "$mm" "$oo" "$cc"; }
case "$a" in
  *"-X PUT"*route-check-probe*) echo PUT >> "$PT/calls"; code=${PUT_CODE:-200};;
  *"-X PATCH"*) echo PATCH >> "$PT/calls"; code=${PATCH_CODE:-200}
                [[ "$code" == 200 ]] && printf '%s' "${PATCH_SETS:-false chunks false false}" > "$PT/cfg"
                touch "$PT/patched";;
  *memories/recall*) echo RECALL >> "$PT/calls"; code=${RECALL_CODE:-200}
                     [[ "$code" == 000 ]] && { printf '%s000' "$tail"; exit 28; };;  # real curl -w prints 000 on timeout
  *route-check-probe/config*) code=200; [[ -e "$PT/patched" ]] && code=${VERIFY_CODE:-200}
                [[ "$code" == 200 ]] && cfgjson;;
  */config*"-o /dev/null"*|*"-o /dev/null"*/config*) code=200;;
  */config*) code=200; printf '{"config":{"enable_reranking":false,"retain_extraction_mode":"chunks","enable_observations":false,"enable_auto_consolidation":false}}';;
esac
printf '%s%s' "$tail" "${code:-200}"
STUB
chmod +x "$T/rcbin/"*
run() { ALERT_KEY=${KEY:-rt} PATH=$RP "$H/ema-route-check.sh" "$@" 2>/dev/null; }
calls() { grep -c "^$1\$" "$PT/calls" 2>/dev/null; }
pfile() { echo "$XDG_STATE_HOME/ema-route-check/probe-connectivity-failed-${KEY:-rt}"; }

probereset; out=$(run --dry-run)
check "probe: settled bank, row since baseline -> ok, no PATCH, one recall" \
  '[[ "$out" == "ok (bank=agent-ema)" && $(calls PATCH) == 0 && $(calls RECALL) == 1 ]]'
SINCE_SQL="started_at >= '\$1'::timestamptz"
check "probe: row count is taken against the timestamp read before the recall" \
  'grep "llm_requests where bank_id" "$PT/calls" | grep -F "$SINCE_SQL" | grep -q "route-check-probe 2026-11-30 12:00:00.123456+00" \
   && [[ $(grep -n clock_timestamp "$PT/calls" | cut -d: -f1) -lt $(grep -n ^RECALL "$PT/calls" | cut -d: -f1) ]]'
ROWS="0 0" probereset; out=$(ROWS="0 0" run --dry-run)
check "probe: no row after recall (and after the retry) -> tracing-off alert" \
  '[[ "$out" == *"ALERT:"* && "$out" == *"wrote no llm_requests row since 2026-11-30 12:00:00"* ]] && [[ $(grep -c "route-check-probe 2026" "$PT/calls") == 2 ]]'
ROWS="0 1" probereset; out=$(run --dry-run)
check "probe: row lands on the 3 s retry (late flush) -> ok" '[[ "$out" == "ok (bank=agent-ema)" ]]'
PCFG="true chunks false false" probereset; out=$(run --dry-run)
check "probe: rerank on -> PATCH, verified by re-read, then recall -> ok" \
  '[[ "$out" == "ok (bank=agent-ema)" && $(calls PATCH) == 1 && $(calls RECALL) == 1 ]]'
for c in 401 403 500; do
  PCFG="true chunks false false" probereset; out=$(PATCH_CODE=$c run --dry-run)
  check "probe: PATCH HTTP $c -> alert, recall skipped" \
    '[[ "$out" == *"ALERT:"* && "$out" == *"PATCHing route-check-probe config"* && "$out" == *"would rerank on OpenRouter"* && $(calls RECALL) == 0 ]]'
done
check "probe: PATCH error classes are distinct (401/403/HTTP n)" \
  '[[ "$(PCFG="true chunks false false" probereset; PATCH_CODE=401 run --dry-run)" == *"authentication failed (HTTP 401)"* \
     && "$(PCFG="true chunks false false" probereset; PATCH_CODE=403 run --dry-run)" == *"permission denied (HTTP 403)"* \
     && "$(PCFG="true chunks false false" probereset; PATCH_CODE=500 run --dry-run)" == *"failed (HTTP 500)"* ]]'
PCFG="true chunks false false" probereset; out=$(PATCH_SETS="true chunks false false" run --dry-run)
check "probe: PATCH 200 but rerank still on when re-read -> alert, recall skipped" \
  '[[ "$out" == *"rerank still on after the rerank-off PATCH"* && $(calls RECALL) == 0 ]]'
PCFG="true chunks false false" probereset; out=$(VERIFY_CODE=403 run --dry-run)
check "probe: re-read after PATCH refused -> rerank unknown alert, recall skipped" \
  '[[ "$out" == *"HTTP 403 -- rerank state unknown, recall skipped"* && $(calls RECALL) == 0 ]]'
PCFG="false full true true" probereset; out=$(PATCH_SETS="false full true true" run --dry-run)
check "probe: rerank off but no-model set did not take -> alert, recall still runs" \
  '[[ "$out" == *"no-model settings did not take after PATCH"* && $(calls RECALL) == 1 ]]'
probereset; out=$(RECALL_CODE=401 run --dry-run)
check "probe: recall 401 -> alert at once" '[[ "$out" == *"recall tracing probe: authentication failed (HTTP 401)"* ]]'
probereset; out=$(TRACE_ENV="HINDSIGHT_API_LLM_TRACE_ENABLED=false" run --dry-run)
check "probe: tracing disabled in the container env -> alert" '[[ "$out" == *"HINDSIGHT_API_LLM_TRACE_ENABLED=false"* ]]'
probereset; out=$(TRACE_ENV="HINDSIGHT_API_LLM_TRACE_SCOPES=recall" run --dry-run)
check "probe: tracing scopes narrowed -> alert" '[[ "$out" == *"_SCOPES are set"* ]]'

# connectivity debounce: quiet on the first failure, alert on the second, per alert key
probereset
out=$(PUT_CODE=000 run)
check "probe: first HTTP 000 -> quiet, debounce file written" \
  '[[ "$out" == *"not alerting yet"* && "$out" != *"ALERT"* && -e "$(pfile)" ]]'
out=$(KEY=other PUT_CODE=000 run --dry-run)
check "probe: another alert key is not armed by this one" '[[ "$out" == *"not alerting yet"* && "$out" != *"ALERT"* ]]'
out=$(PUT_CODE=000 run --dry-run)
check "probe: --dry-run on second failure alerts but keeps the file" '[[ "$out" == *"ALERT:"*"unreachable (HTTP 000)"* && -e "$(pfile)" ]]'
out=$(run --dry-run)
check "probe: --dry-run clean run does not clear the file" '[[ "$out" == "ok (bank=agent-ema)" && -e "$(pfile)" ]]'
out=$(run)
check "probe: clean run clears the debounce file" '[[ "$out" == "ok (bank=agent-ema)" && ! -e "$(pfile)" ]]'
ROWS="ERR" probereset
out=$(ROWS=ERR run --dry-run)
check "probe: psql error on the row count is connectivity-class (quiet first)" \
  '[[ "$out" == *"cannot read llm_requests for the tracing probe"*"not alerting yet"* || "$out" == *"not alerting yet"*"cannot read llm_requests"* ]] && [[ "$out" != *"ALERT"* ]]'
probereset; out=$(RECALL_CODE=000 run)
check "probe: recall with no response -> quiet first" '[[ "$out" == *"not alerting yet"* && "$out" != *"ALERT"* && -e "$(pfile)" ]]'
out=$(RECALL_CODE=000 run --dry-run)
check "probe: recall with no response twice -> alert" '[[ "$out" == *"ALERT:"*"recall tracing probe got no response"* ]]'
probereset; out=$(PUT_CODE=000 run)
mkdir -p "$XDG_STATE_HOME/hindsight-route-check"; echo 2026-11-30T11:00:00Z > "$XDG_STATE_HOME/hindsight-route-check/down-rt"
out=$(PUT_CODE=000 run)
check "probe: recovery from a recorded outage clears the debounce (no alert right after restart)" \
  '[[ "$out" == *"not alerting yet"* && "$out" != *"ALERT"* && ! -e "$XDG_STATE_HOME/hindsight-route-check/down-rt" ]]'
