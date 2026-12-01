# Per-agent Hindsight memory for multica (omp / pi wrapper)

Give each multica agent its own [Hindsight](https://github.com/vectorize-io/hindsight)
memory bank, with a per-agent scope and a set of durable "mental model" summaries.

The `pi` wrapper (omp variant) maps a couple of per-agent env vars to omp's
`HINDSIGHT_*`, so no per-bank wiring is needed beyond setting env in multica.

## Files

| File | Purpose |
|---|---|
| `manifest.json` | **Your input — not committed** (copy `manifest.json.example`, fill it in) |
| `manifest.json.example` | Minimal schema reference for the manifest |
| `create-banks.sh` | Create/patch each selected agent's bank and import its mental models |
| `set-agent-envs.sh` | Set `LWD_HINDSIGHT_BANK_ID` + `LWD_HINDSIGHT_SCOPING` on each selected agent |

## Prerequisites

- `multica` CLI authenticated (agent owner or workspace admin)
- `jq`, `curl`, `python3`
- A Hindsight server, and agents running through the `pi` wrapper (omp variant)

## How it works

`set-agent-envs.sh` sets two env vars per agent:

- `LWD_HINDSIGHT_BANK_ID=agent-<slug>` → wrapper exports `HINDSIGHT_BANK_ID`
- `LWD_HINDSIGHT_SCOPING=global|per-project-tagged` → wrapper exports `HINDSIGHT_SCOPING`

The wrapper also exports `HINDSIGHT_RETAIN_EVERY_N_TURNS=1` (multica runs are
single-turn, so every run retains).

Scoping:

- **`global`** — one flat bank per agent. Simple; omp's `user-preferences` seed applies.
- **`per-project-tagged`** — the *same* bank id, but each retain is tagged
  `project:<cwd-basename>`. Recall returns this project's memories plus the
  untagged agent-level ones, and omp's project-scoped mental models
  (`project-conventions`, `project-decisions`) apply. Use it for project-bound
  agents (dev, sysadmin); `global` otherwise.

Note omp's config default is `per-project`, which turns the bank id into a
*prefix* (`<id>-<cwd-basename>`). The wrapper overrides scoping so the id is exact.

## Manifest

See `manifest.json.example`. Top level:

| Field | Meaning |
|---|---|
| `hindsight_api` | Base URL of the Hindsight server (overridable with `HINDSIGHT_API`) |
| `agents[]` | One entry per agent |
| `agents[].agent_id` | multica agent id |
| `agents[].bank_id` | Hindsight bank id (`agent-<lowercase name, spaces removed>`) |
| `agents[].scoping` | `global` or `per-project-tagged` |
| `agents[].selected` | Only `true` entries are processed |
| `agents[].reflect_mission` / `retain_mission` / `observations_mission` | Bank missions (agent-specific instructions to the memory pipeline) |
| `agents[].mental_models[]` | Standing summaries imported into the bank |

Build the agent list from multica:

```bash
multica agent list   --output json > /tmp/agents.json
multica runtime list --output json > /tmp/runtimes.json
```

Only agents on omp/pi-protocol runtimes consume `HINDSIGHT_*`; mark everything
else `selected: false`.

## Mental models

Imported into every selected bank. Injected into the agent's instructions at
boot (omp loads existing models; it does not overwrite them). Matched by `id`,
so re-running updates them.

| id | name | source_query (summary) |
|---|---|---|
| `user-preferences` | User Preferences | durable preferences in coding style, tooling, communication, review |
| `red-lines` | Red Lines & Standing Rules | standing "do not do this" instructions meant to persist |
| `where-things-live` | Systems of Record & Locations | locations of sources of truth — **not their volatile contents** |
| `decision-log` | Decision Log | durable decisions with rationale, incl. supersessions |
| `failure-modes` | Failure Modes & Fixes | recurring failures and fixes, with version/date context |

Guiding rule: store durable principles, decisions, and **pointers** to sources of
truth — never the volatile contents of a source (host lists, current goals,
ticket state). Those belong in the source, not in memory.

## Apply

```bash
cd hindsight
cp manifest.json.example manifest.json   # then fill it in
ONLY=<name-or-bank> ./create-banks.sh    # canary: one bank + its mental models
./create-banks.sh                        # the rest
ONLY=<name-or-bank> ./set-agent-envs.sh  # canary: one agent
./set-agent-envs.sh                      # the rest
```

Both scripts accept `ONLY=<regex>` (matches name or bank id, case-insensitive)
and `MANIFEST=<path>`.

`create-banks.sh` is idempotent: `PUT`/`PATCH` are upserts and `/import` matches
mental models by `id`. `set-agent-envs.sh` reads each agent's current
`custom_env`, re-sends every existing key as the CLI's `****` sentinel (which
preserves the stored value), adds the two hindsight vars, then re-reads and
verifies the prior keys survived. It **fails closed**: if an agent's env cannot
be read, it skips that agent rather than replacing it. Secrets are never read
into the payload or printed.

## Caveats

- Bank ids cannot be renamed. A typo leaves an empty bank behind.
- Mental models are generated server-side (via reflect) asynchronously. Every
  refresh is an LLM call. Keep `refresh_after_consolidation: false`: with it on,
  a busy bank refreshed each model ~27 times a day (FOV-2242). Auto-recall never
  reads mental models; only `hindsight_reflect` does.
- Hindsight does not expire facts that silently become false. Prefer durable
  facts/pointers, and curate the rest (`PATCH .../memories/{id}` to invalidate).

## Scheduled jobs on devbox3 (FOV-2242)

- `daily-refresh.sh` (name predates the change): refreshes a mental model at most once an
  hour (`MIN_AGE`, default 3000 s so each hourly run qualifies despite timer jitter; JC 2026-10-25), and only if its bank consolidated since
  its last refresh. The cap is per model, not per conversation turn.
  At most one attempt per model per `MIN_AGE` (state in
  `~/.local/state/hindsight-refresh/`), so a queued or failing refresh isn't
  re-posted hourly. Skips while recall is failing, or if the logs can't be read.
  Timer: `hindsight-refresh.timer`, hourly, so a skipped run is retried.
- `refresh-off.sh --apply` runs as `ExecStartPre` of the same service. It switches
  `refresh_after_consolidation` off on any model that has it on, because omp clients
  still seed new banks with it on (agent-dsa, 2026-10-25). Hindsight 1.1 note: bank lists
  are paginated (`?limit=1000`), and model lists omit `trigger` unless `detail=content`.
- `openrouter-alert.sh`: opens one urgent Multica issue for JC when OpenRouter
  returns 402 (out of credit) in the hindsight logs, or when the logs can't be
  read. 402s already alerted on are remembered in `~/.local/state/openrouter-alert/`. If `OPENROUTER_MGMT_KEY` is
  set in `~/.config/openrouter-alert.env`, it also alerts when the balance falls
  below `OPENROUTER_MIN_USD` (default 10). Timer: `openrouter-alert.timer`, every 15 min.

- Alerts are deduped per kind (`alert_key=openrouter-credit` /
  `hindsight-logs-unreadable`, plus the id in `~/.local/state/openrouter-alert/open-<kind>`).
  **Close the alert issue after topping up**, or it stays silent.
- Accepted residual risk: if `openrouter-alert.sh` itself fails every run (e.g.
  Multica auth expired), nothing notices. Same class as the FOV-2067 dead-man; not built.

Install (keep `/opt/projects/tools/multica-local-workdir` on `main`: the units run from it):

```sh
H=/opt/projects/tools/multica-local-workdir/hindsight
install -m 600 /dev/null ~/.config/openrouter-alert.env   # optional OPENROUTER_MGMT_KEY / OPENROUTER_MIN_USD
ln -s $H/systemd/*.service $H/systemd/*.timer ~/.config/systemd/user/
systemctl --user daemon-reload && systemctl --user enable --now hindsight-refresh.timer openrouter-alert.timer \
  ema-route-check.timer intern-route-check.timer fostersa-route-check.timer iapgsup-route-check.timer
```

Rollback: `systemctl --user disable --now hindsight-refresh.timer openrouter-alert.timer ema-route-check.timer intern-route-check.timer fostersa-route-check.timer iapgsup-route-check.timer`, then remove the links.
To restore per-consolidation refresh: first delete the `ExecStartPre` line from
`systemd/hindsight-refresh.service` and `systemctl --user daemon-reload` (otherwise the next
hourly run switches it back off), then `hindsight/refresh-off.sh --apply true`.
Tests: `hindsight/tests/fake-binaries.sh` (no live writes).

## Per-bank LLM routing (FOV-2945)

Hindsight 1.1 can't pick the LLM per bank through the bank config API: model and provider
are server-wide. `ext/bank_llm_routes.py` is an LLM request extension. Hindsight asks it
once per LLM call (retain, consolidation, reflect, mental-model refresh), with the bank id.
Listed banks go to another alias on the same LiteLLM gateway, with Hindsight's own key.
Every other bank keeps `memory`.

Live since 2026-11-24 on devbox3: `agent-ema` → `qwen3.8-flash-next` (tripster pool only,
no hosted fallback), so her memory stays in house (register row K2, FOV-2938). The bank
also has `enable_reranking=false` (no OpenRouter rerank) and `consolidation_llm_parallelism=1`.

Since 2026-11-25 (FOV-2962) the bank uses no model for retain either:
`retain_extraction_mode=chunks`, `enable_observations=false`, `enable_auto_consolidation=false`.
Retain stores raw chunks (only TEI embeddings run). The route above is now only used by
reflect, which still times out at 300 s on the tripster pool.

`agent-intern` has the same four settings and, since 2026-11-25, the same route
(`agent-intern=qwen3.8-flash-next`): Intern loads no memory plugin, but the Hindsight API and
`/mcp/` take no auth on the tailnet, so anyone could reflect on his bank.

`agent-fostersa` and `agent-iapgsup` (FOV-2971, register row K1: they read iaptic production
data) have the same four settings and the same route since 2026-11-25 17:45 UTC.

- Deployed copy: `/opt/projects/tools/hindsight/ext/`, mounted read-only at `/opt/fovea-ext`.
  Env in the compose file: `PYTHONPATH`, `HINDSIGHT_API_LLM_REQUEST_EXTENSION`,
  `HINDSIGHT_API_LLM_REQUEST_BANK_MODELS`, `HINDSIGHT_API_LLM_REQUEST_TIMEOUT`.
- Check: `docker logs hindsight | grep 'bank_llm_routes: bank='` (one line per routed call).
- Tests: `hindsight/tests/test_bank_llm_routes.py` (unit) and `test_no_fallback.py`: when the
  routed LLM fails, Hindsight retries on it and then fails the call. It never falls back to the
  server's `memory` model. That holds while no `HINDSIGHT_API_LLM_<n>_*` chain members are set.
  A failed retain is retried later by the worker, still routed. Commands in the docstrings.
  `test_no_fallback.py` uses Hindsight internals (`memory_engine._current_bank_id`), pinned to
  1.1.0-slim. Re-run both tests on every Hindsight upgrade: a break means re-check the routing.
- Watch: `ema-route-check.sh` (timer `ema-route-check.timer`, every 15 min) opens one urgent issue
  for DSA if any of these happens: Ema's bank (key `agent/ema`, metadata `hindsight_bank`) is
  missing from the route map, the extension logged no route at startup, reranking is back on,
  one of the no-model settings is undone, the bank made a model call (consolidation, reflect,
  or retain outside chunks mode) with no routed call, or Hindsight's `llm_requests` shows a
  call for the bank on any model other than its route (hosted LLM or OpenRouter rerank), or
  its tracing probe failed: the check recalls once on the scratch bank `route-check-probe`
  (rerank off, no memories) and requires the recall to have traced one `llm_requests` row --
  proof the table is still being written. A server-wide row-count canary would not do: quiet
  hours write no rows for up to ~70 min and false-alerted at night (FOV-3010).
  If Hindsight is unreachable, the check stays quiet for up to 30 min of down time: "up"
  means the bank config answers HTTP < 500 and Hindsight's embedded Postgres answers
  "select 1" (a booting server can 503 or serve while its DB is still initialising). Each
  down cycle records down-since under `~/.local/state/hindsight-route-check/`; past the 30
  min restart grace (maximum silence ~45 min with cycle timing) it alerts as an outage --
  "Hindsight unreachable for N min" -- instead of a routing problem (FOV-3002, hardening in
  FOV-3002a; covers restart windows, crash loops and dead containers). The outage alert
  dedupes under its own key (`<alert_key>-outage`) so an open routing issue cannot silence
  it, and a corrupt down-since record (unparsable or from a clock jump) restarts the grace
  clock rather than trusting it.
  The startup route line is checked once per container start and remembered in
  `routes-seen-<alert_key>` in that state dir: Docker rotates the log (10 MB x 3, about 5 days),
  so the line is gone on a long-lived container (false alert, FOV-3194).
  Spend logs can't do the hosted-call check: their rows carry no bank id. `--dry-run` prints
  the verdict.
  `intern-route-check.timer` runs the same script with `ROUTE_BANK=agent-intern`
  (`alert_key=intern-hindsight-route`); `fostersa-route-check.timer` and `iapgsup-route-check.timer`
  likewise (`alert_key=<name>-hindsight-route`).
- Alert "no-model settings undone": someone changed the bank config. Re-apply with
  `curl -X PATCH 127.0.0.1:18888/v1/default/banks/<bank>/config -H 'content-type: application/json'
  -d '{"updates":{"retain_extraction_mode":"chunks","enable_observations":false,"enable_auto_consolidation":false,"enable_reranking":false}}'`,
  then find out who changed it (`docker logs hindsight | grep 'Updated bank config for <bank>'`).
  Facts extracted while it was undone went to the routed model, not a hosted one, as long as
  the route check is clean.
- Cancelling a running job: `DELETE .../operations/<id>` only marks it `cancelled`; a job
  already inside an LLM call keeps running until Hindsight restarts (FOV-2962).
- Queue: `curl -s '127.0.0.1:18888/v1/default/banks/agent-ema/operations?status=pending' | jq .total`.
  Ema saves at most ~11 times a day (gate log, 14 days), so about 3.3 h/day of pool time, no backlog.
- Known limits: the tripster pool takes ~6 min per retain call (async, fine) and ~12 min
  per consolidation call. Reflect has a server-wide 300 s wall clock, so a reflect on
  `agent-ema` times out; the tripster call behind it keeps running (one ran 588 s). Ema hasn't called reflect in 14 days and has no mental models.
  Calls that Hindsight doesn't tie to a bank keep the server LLM; none were seen.
- Undo: remove those 4 env lines and the `./ext` mount, then `docker compose up -d`; disable
  all four `*-route-check.timer` units too, or they alert.
