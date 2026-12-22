# multica-local-workdir

Thin shell wrappers that let [multica](https://multica.ai/) agents work directly inside your local project directory — so project-scoped skills, slash commands, MCP servers, and settings actually load — without patching multica itself.

## The problem

multica creates a per-session **workspace directory** (e.g. `~/multica_workspaces/<uuid>/.../workdir`) and runs the agent CLI from there. As a result:

1. **Project-scoped configuration isn't loaded.** Skills, slash commands, subagents, MCP servers, settings, hooks — everything that lives under `<project>/.claude/` or `<project>/.opencode/` — is keyed strictly off the agent's CWD. Running from the workspace means none of it loads.
2. **The workspace's instructions file is the only one that loads.** multica writes a `CLAUDE.md` (or `AGENTS.md`) into the workspace with agent-specific behaviour instructions. If you `cd` into the project to fix #1, you lose those.
3. Dev agents working on large monorepos or heavy setup projects need to go fresh for every session.

These wrappers fix those: they `cd` into the project so project-scoped config loads, then re-inject the workspace's instructions file into the agent's system prompt.

## Install

```bash
git clone https://github.com/j3k0/multica-local-workdir.git
cd multica-local-workdir
cp .env.example .env   # then edit — set MULTICA_SERVER_URL
./multica-daemon
```

## The bin/multica shim (agent runs only)

FOV-2094: the claude/pi/omp/opencode wrappers prepend this repo's `bin/` to
PATH and export `LWD_AGENT_RUN=1`, so inside an agent run a bare `multica`
resolves to [bin/multica](bin/multica) — a shim in front of the real CLI. Inside
an agent run, mutating issue commands (`comment add`, `status`, `assign`,
`update`, `create`) additionally run through the gate, [bin/multica-gate.py](bin/multica-gate.py)
(FOV-2094 step 3), which logs the call to `logs/multica-shim.log` and applies
the handoff policy below. Everything else passes through byte-identical: argv,
stdin, stdout, stderr and exit code are the real CLI's. The marker (not the PATH) is what tells the
shim an agent is running: `multica-daemon` and JC's shell get neither the PATH
prefix nor the marker, so their `multica` is always the real, ungated CLI.
Don't unset the marker inside agent environments; the wrappers re-assert PATH
and the marker after sourcing `.env`, so it stays on even if `.env` clobbers it
(a clobbered marker is logged in `claude.log`/`pi.log`; a clobbered PATH is
silently repaired). Two caveats: `bin/multica` reads
`MULTICA_BIN` from `.env` but deliberately exports nothing from it — it is NOT
an env loader; get `MULTICA_SERVER_URL` etc. from the daemon's `.env`. And the
shim is a mistake-catcher, not a security boundary (see the FOV-2096 spike:
agents hold a live `MULTICA_TOKEN` and can run the real CLI by absolute path).

### Handoff gate (`bin/multica-gate.py`, FOV-2097)

**Deployed state (2026-12-22).** Every agent on devbox3, gravity and verity is behind the shim
and the gate **refuses** policy breaks (`LWD_GATE_MODE=enforce` in `.env`, no
`LWD_GATE_AGENTS`, no `LWD_GATE_ENFORCE_*` lines; on devbox3 Secretary joined
on 2026-12-08, gravity and verity went to refuse mode on 2026-12-16). The code default is still `warn`, so a fresh clone without that
`.env` line warns only. Per host:

| host | state | source |
|---|---|---|
| devbox3 | enforce, all agents | `.env` read 2026-12-22 |
| gravity | enforce, all agents (`LWD_GATE_MODE=enforce` is its only `LWD_GATE` line), checkout `95530d5` | GSA `grep` of `.env`, FOV-3523 (2026-12-22) |
| verity | enforce, all 8 agents (`LWD_GATE_MODE=enforce` is its only `LWD_GATE` line), checkout `95530d5` | VSA `grep` of `.env`, FOV-3523 (2026-12-22) |

Check a host with `grep LWD_GATE .env` in its checkout; the log lines
`|gate|warn|` vs `|gate|enforce|` in `logs/multica-shim.log` show what actually
ran. Keep this table in step with the hosts.

Modes via `LWD_GATE_MODE` (default `warn`): warn prints advice and lets
plain commands through; `enforce` refuses policy-breaking plain commands
(exit 3). Flip it with `LWD_GATE_MODE=enforce` in `.env` (the wrappers source
it with `set -a`) or per agent via multica agent env; other knobs are listed
in `.env.example`. Read commands are never gated, and unreadable issue data
fails open (checks skip, logged). If the gate itself crashes, the raw command
runs. Exit 4 = the comment was posted but a handoff side step (assign, status,
metadata) failed; stderr says what to fix. When a `--next` post fails, the gate
restores the previous assignee, status and `waiting_on` it had changed (and
says "HANDOFF DID NOT LAND"). If the `issue get` failed, it never changed
ownership, so there is nothing to restore; it says so instead. A failed
side step after a successful post is not undone (exit 4: fix it by hand).
`--next`/`--next-human` refuse on a closed issue (done/released/cancelled) and clear a stale
`waiting_on` (the inbox treats that key as authoritative).

New flags, always translated (the real CLI doesn't know them — malformed use
is refused in both modes; on gated commands argv may also be normalised
`--f=x` → `--f x`):

- `comment add --next <agent>` — the comment declares the next actor. The shim
  injects a real `mention://agent/<id>` link to the first line if the body
  has none (a prose name does not count), and refuses when the body mentions
  any other agent. Ownership is set BEFORE the post (assign `--no-start` +
  mention = exactly one run, seeing the right assignee/status); status is set
  to `in_progress`.
- `--next-human <name>` — post the comment, `assign --no-start` the human,
  then `in_review` — or `blocked` when combined with `--waiting-on "<what,
  until when>"` (which also sets the `waiting_on` metadata key).
- `--no-next-actor` — appends the literal line `No next actor.`; only valid
  when the issue is already finished (in_review/done/released/cancelled) or
  parked: `blocked` with `waiting_on` set (FOV-2098m).
- `--progress` — a mid-run note; mentions nobody. Refused if the body carries
  a mention (a mention dispatches a paid run).
- `issue status <id> blocked --waiting-on "..."` — sets `waiting_on`
  metadata first, then strips the shim flag and calls the CLI.

Policy on plain commands:

- `issue status done` — refused in enforce with "closing is a human's call"
  (agents in `LWD_GATE_DONE_AGENTS` excepted, logged);
  hand off via `comment add --next-human`. Warned in warn mode (counted,
  switched off after the canary).
- `issue status todo` on an assigned issue — refused (it dispatches
  the assignee now, with no comment); `blocked` requires `--waiting-on`;
  `in_review` requires a human assignee.
- raw `issue assign` / `issue update --assignee*` — refused: assignment alone
  starts a run with no comment; use `comment add --next` (`--no-start` and
  `--unassign` pass: neither starts a run).
- `issue create --status done|in_review`, or `blocked` with an assignee —
  refused (create it, then set the status the right way).
- `issue create` of a release issue for a product with a Release Captain
  (FOV-2476: triominos-server `TS:`/`TP:`, triominos-client `TRI:`/`TC:`,
  Leekha Android `LO:`, iaptic billing `IB:`; title tests in
  `RELEASE_PRODUCTS`) — refused unless the caller is that product's RC. The
  message names the open standing issue (metadata `release_product=<product>`)
  and says to mention the RC there with the PR and rollout notes (FOV-2479).
  Known limit: only `create` is checked; `issue update --title` can still
  rename an existing issue into a release title.
- Forbidden-to-dispatch agents (`Integrity`, `Librarian`, the three APMs;
  override with `LWD_GATE_FORBIDDEN`) can neither be `--next`-ed/mentioned as
  the next actor, nor dispatch agents themselves.
- Handing back to the agent who wrote the latest comment is noted as a paid
  loop (advisory — “without new information” is a judgment call; the inbox
  safety net still owns undeclared run endings).

Tests: `test/multica-shim.test.sh` (passthrough, resolution, marker, log,
flag probe) and `test/multica-gate.test.sh` (gate branches, fake CLI).

### Canary and deploy (FOV-2098)

- `LWD_GATE_AGENTS` (`.env` or per-agent env; comma list, matched against the agent name, case-insensitive; quote names with spaces) puts only those agents behind the shim. Empty/unset = everyone, which is the deployed state, so deleting the line
  is **not** a rollback any more (see "Rollback" below). Agents outside the list log `|gate|bypass|not-in-list|` in `logs/multica-shim.log`. Since FOV-2098k every log line carries the running agent as `@Name` right before the command (`ts|gate|<mode>|<decision>|@Name|<argv>`, `ts|agent|@Name|<argv>`); older lines lack the field.
- Multica >=0.8 tells agents to run `"$MULTICA_CLI_PATH"` (the daemon's CLI, by absolute path) instead of `multica` from PATH. For agents behind the shim the wrappers point `MULTICA_CLI_PATH` at `bin/multica` and pass the daemon's CLI on as `MULTICA_BIN` (unless already set), so that path is gated too (`test/cli-path.test.sh`).
- `LWD_GATE_ENFORCE_AGENTS` runs the gate in enforce mode for just those agents; everyone else stays in `LWD_GATE_MODE`. `LWD_GATE_ENFORCE_EXCEPT` does the opposite (FOV-2098o): refuse for every agent except those listed. It wins when both are set. Neither is set in the deployed state; Secretary's temporary warn-only exemption (`LWD_GATE_ENFORCE_EXCEPT=Secretary`, waiting on FOV-2099) ended 2026-12-08.
- **After every pull/deploy run `bin/deploy-check.sh`** (add `--no-tests` on a slow box). It checks the real agent binaries (`PI_BIN`, `OMP_BIN`, `CLAUDE_BIN`, `OPENCODE_BIN`), the wrapper paths, the shim, the gate, `python3`, and both test suites, then comments on FOV-2098 and exits 1 on failure. It catches the 2026-10-08 class (stale binary path, every launch `exit 127` in 0 s). Restart the daemon with `multica-daemon-restart-when-idle`.
- **Rollback (full rollout), mildest first.** Edit `.env` on the host, then
  run `multica-daemon-restart-when-idle`:
  1. Stop refusing, keep the shim and its log: replace `LWD_GATE_MODE=enforce`
     with `LWD_GATE_MODE=warn`. To exempt only some agents instead, keep
     enforce and add `LWD_GATE_ENFORCE_EXCEPT=<Name,...>`.
  2. Fewer agents behind the shim: `LWD_GATE_AGENTS=<comma list>` (the
     12-agent canary list sits commented in devbox3's `.env`). Agents not
     listed get no PATH prefix and no marker, so their `multica` is the real CLI.
  3. No shim for anyone: `LWD_GATE_AGENTS=none` (any name no agent has). The
     wrappers then skip the PATH prepend for every run. `claude` and `pi` log
     `shim skipped` per launch in their own `logs/claude.log` / `logs/pi.log`;
     `opencode` skips silently.

  `multica-daemon` unsets every `LWD_GATE_*` after sourcing `.env`
  (`0de14d3`), so on an up-to-date daemon the edit applies at each agent's
  next launch (runs in progress keep their old mode) and the restart is a
  safety step. On a daemon started before `0de14d3` the restart is required:
  its stale copy of the knobs beats `.env` (see
  `/opt/shared/memory/tools/multica/lwd-gate-agents-needs-daemon-restart.md`).
  Verify from the `|gate|` lines in `logs/multica-shim.log` after the next
  runs, not by reading `.env` alone (with no shim, step 3, that log gets no
  new lines; look for `shim skipped` in `claude.log`/`pi.log` instead).
- Run the test suites with `</dev/null`; an open stdin hangs stub CLIs that `cat`.

## Telling the wrapper which project to use

Set `LOCAL_WORKING_PATH=/abs/path/to/project` in the environment multica launches agents under. (Alternatively, append `--working-directory <path>` to the agent's extra args in multica's per-agent configuration.)

## Set agent concurrency to 1

In each agent's multica configuration, set `concurrency: 1`. Two sessions of the same agent running concurrently would share the same project directory — lock files, git state, and edits would step on each other.

## Example agent configuration

![Agent configuration in multica: LOCAL_WORKING_PATH set under Environment, Concurrency set to 1](docs/agent-config.png)

## Setting the effort level (claude)

Set `LWD_EFFORT=<level>` and the `claude` wrapper injects `--effort <level>` (unless the caller already passed `--effort`). Valid levels are `low`, `medium`, `high`, `xhigh`, `max`; an unknown value fails loud rather than letting claude reject the flag mid-session.

Because env vars can be set **per agent** in multica, a per-agent `LWD_EFFORT` is effectively dynamic effort classification: give each agent the effort its job warrants — `max` for an orchestrator or code reviewer, `low` for a trivial-chore agent — without the wrapper inspecting the (streamed) prompt. Set it globally in `.env` as a default, or per-agent in multica; ambient values win over the `.env` default, and a provider file may pin its own effort (priority: ambient env > provider file > .env). For **per-task** effort, see below.

## Per-task settings from issue labels (claude)

For effort (and a few other knobs) that vary **per task** rather than per agent, the `claude` wrapper reads settings from the issue's **labels**. multica writes the task's `multica issue get <id>` command into the workspace `CLAUDE.md`, so the wrapper can pull the issue ID, fetch the issue, and apply its labels — all without reading the (streamed) prompt.

Add labels named `key: value` to the issue, e.g.:

```
effort: high
model: claude-opus-4-8
provider: deepseek
path: /abs/path/to/project
```

Each label maps to the matching env knob (`effort`→`LWD_EFFORT`, `model`→`LWD_MODEL`, `provider`→`LWD_PROVIDER`, `path`→`LOCAL_WORKING_PATH`); add only the ones you want, and `effort: …` alone is the common case. Any other label (no colon, or another key like `area: billing`) is ignored by the wrapper — labels keep working as regular labels.

Parsing is forgiving: the name is split on the **first** colon (so `model: qwen3:32b` keeps its colon), the key is case-insensitive, the value is whitespace-trimmed, and one pair of surrounding double quotes is dropped (`path: "/x y"` works).

Labels are configuration, not instructions, so when settings labels are present the wrapper appends a note to the agent's system prompt saying they're wrapper config and not part of the task. (Settings used to live in a `# Task Settings` block in the issue description; such a block is still *detected* — the agent is told to ignore it — but **no longer parsed**. Migrate old blocks to labels.)

Task settings take the **highest priority** — above per-agent (custom args / ambient env) and global (`.env`). Notes:

- **Only the assigned agent gets them.** The labels describe how the task's assigned work should run, so the wrapper applies them only when the running agent *is* the work's owner: the issue is assigned to this agent (`assignee_type: agent`), or to a squad this agent **leads**. Any other agent invoked on the same issue (a different agent, a squad member who isn't leader, a human/`member` assignee, or an unassigned issue) runs with its own config and ignores the labels. The wrapper learns its own agent id from the `You are: … (ID: …)` line in the workspace `CLAUDE.md`; if it can't determine that or the assignee, it errs toward *not* applying.
- Needs `jq` on `PATH`; without it, task settings are silently skipped.
- Invalid values are ignored with a line in `claude.log` (never abort) — e.g. an effort outside `low|medium|high|xhigh|max`, an unknown provider, or a non-existent path.
- `model` resolves per backend: on the native Anthropic backend the wrapper injects `--model` (unless the caller already passed one); with a provider active the provider file consumes `LWD_MODEL` as before. Either way a `model:` label works.
- It runs a `multica issue get` on every launch (~0.3s). Opt out with `LWD_TASK_SETTINGS=0`.
- `provider` and `path` let issue authors source a provider script / relocate the working dir; fine for self-hosted with trusted issue authors, otherwise opt out.
- A `path:` pointing at a folder the sandbox user `multica-sbx` can write (or one under such a folder, or where it or a parent holds a `CLAUDE.md`/`AGENTS.md`/`.claude`/… it can write) is **refused** and the agent starts in its default dir (`REFUSED path` in the log). The sandbox account can set labels and assign main-runtime agents, so without this it could start an unsandboxed agent in a folder of planted instructions (FOV-2510). Checked by `bin/lwd-path-guard` (symlinks resolved, POSIX ACLs honoured, fails closed); test: `bash test/path-guard.test.sh`. Same rule in the `pi` wrapper.

## Allowing project MCP servers (claude)

multica injects `--strict-mcp-config` into the `claude` CLI, which makes claude ignore any MCP servers configured in the project (`.claude/settings.json`) or in the user's claude config. That's a sensible default for multica's hosted SaaS, but on a self-hosted setup the operator owns the project and usually wants those servers to load (see [multica#2532](https://github.com/multica-ai/multica/issues/2532)).

Set `LWD_ALLOW_MCP=1` in `.env` (or per-agent in multica) and the `claude` wrapper strips the flag before exec'ing the CLI. Default is off — only opt in if you trust every MCP server the project can reach. The env var can also be set per agent in multica.

## oh-my-pi (omp)

multica (≥0.4.21) natively detects `omp` and registers an **Oh-My-Pi** runtime per workspace, so basic omp use needs no wrapper. Since CLI 0.4.26 there is also a `MULTICA_OMP_PATH` override (verified 2026-08-18), and `multica-daemon` exports it pointing at the `omp` shim here — so on machines launched via this repo's `multica-daemon`, the native Oh-My-Pi runtime itself runs through the wrapper (per-agent `LOCAL_WORKING_PATH`, `pi-providers/*.yml` overlays, task labels; the shim pins `LWD_PI_VARIANT=omp`). Just restart the daemon:

```bash
./multica-daemon   # or: multica daemon restart, if it was started via this script
```

On machines where the daemon is started *without* this repo's `multica-daemon`, the alternative is a **custom runtime profile** pointed at the `omp` shim (omp speaks pi's protocol, so the profile's protocol family is `pi`):

```bash
./set-omp-profile   # creates the "Oh-My-Pi LWD" profile + pins this machine to ./omp
multica daemon restart   # when convenient — re-registers runtimes
```

Then create agents on the *Oh-My-Pi* runtime (or *Oh-My-Pi LWD* in the profile case) and set their env in multica (`LOCAL_WORKING_PATH`, `LWD_PROVIDER`, `LWD_EFFORT`, …, concurrency 1) — same contract as the `pi` wrapper.

Also consider the native alternative first: a **project resource** of type `local_directory` (`multica project resource add <project> --type local_directory --local-path /abs/path --daemon-id <id>`) makes multica itself run the project's tasks in that directory — one per project per daemon, with native serialization (`in_place`) or per-task git worktrees (`worktree`). It covers per-machine path differences but **not** several directories per project on one machine or per-agent paths — that's what the wrapper remains for. If both are configured for the same run, the wrapper's path wins and logs a warning to `logs/pi.log`.

### Per-agent hindsight memory bank (omp)

omp's hindsight backend scopes memory **per working directory** by default, and multica runs every task from a scratch workspace (`~/multica_workspaces/<uuid>/.../workdir`) — so all of an agent's runs share one `omp-workdir` bank, indistinguishable from every other agent's. Set `LWD_HINDSIGHT_BANK_ID=<id>` per agent in multica (lowercase alnum plus `. _ -`) and the `pi` wrapper exports `HINDSIGHT_BANK_ID=<id>`, giving that agent one named bank across all of its tasks and projects. The scope is `LWD_HINDSIGHT_SCOPING` (default `global`; also `per-project-tagged`, see below):

```bash
multica agent env set <agent-id> LWD_HINDSIGHT_BANK_ID=iapg-sup
```

The wrapper also exports `HINDSIGHT_RETAIN_EVERY_N_TURNS` (default `1`, override with `LWD_HINDSIGHT_RETAIN_EVERY_N_TURNS`). omp's own default is 3, counted in cumulative user turns per session — multica's print-mode runs are single-turn, so without this a task thread that is never resumed retains nothing, and a resumed one only starts retaining on its third run.

Notes and caveats:

- **Scoping** (`LWD_HINDSIGHT_SCOPING`, default `global`) is applied *only* with an explicit bank id. `global` = one flat bank per agent. `per-project-tagged` = the *same* bank id, but each retain is tagged `project:<cwd-basename>`: recall returns this project's memories plus the untagged agent-level ones, and omp's project-scoped mental models (`project-conventions`, `project-decisions`) apply. Use it for project-bound agents (dev, sysadmin); `global` for role agents (support, PM, CoS). omp's config default is `per-project`, which turns the id into a *prefix* (`<id>-<cwd-basename>`) — the wrapper overrides it so the id is exact.
- **A global bank gets `user-preferences` as its only mental model.** omp seeds its mental models per scope, and the two project-scoped seeds (`project-conventions`, `project-decisions`) don't apply to `global`. If per-agent-per-project memory turns out to matter more than one flat bank, the fallback is `HINDSIGHT_SCOPING=per-project-tagged`: same exact bank id, all three mental models, but recall is filtered by a `project:<dir>` tag.
- Resolved per launch with the usual layering (per-agent env > `.env`), logged to `logs/pi.log` alongside the bank id so the effective routing is visible. An empty or invalid id is ignored with a log line — it never aborts the run — and agents without the knob keep omp's config defaults, exactly as before.
- Setting `HINDSIGHT_BANK_ID` directly in an agent's env also works, but without the wrapper's scoping override it keeps the per-directory prefix behavior — prefer `LWD_HINDSIGHT_BANK_ID`.
- Bank ids are auto-created on first retain and cannot be renamed, so a typo quietly leaves an empty bank behind.

### Switching an agent from omp to vanilla pi

omp and vanilla pi share almost the same session file format. The one difference is that omp writes a `{"type":"title",...}` line before the session header, and vanilla pi rejects any file that doesn't start with the header. So after an agent moves from `LWD_PI_VARIANT=omp` to `pi`, every resumed issue used to fail at startup with `pi exited with error: exit status 1` (multica's daemon log shows `Session file is not a valid pi session`).

The `pi` wrapper now handles this. On the vanilla pi variant, if the `--session` file starts with omp's title line, it runs `omp-session-to-pi` on that file before launching, and logs the result to `logs/pi.log`. The original is kept as `<file>.omp.bak`. To convert every old session at once:

```bash
./omp-session-to-pi --dry-run ~/.multica/pi-sessions/*.jsonl   # preview
./omp-session-to-pi --quiet   ~/.multica/pi-sessions/*.jsonl   # convert (writes .omp.bak backups)
```

Agents still running omp keep creating title-first files, so the automatic conversion in the wrapper stays in place even after a batch run.

## Routing claude through a different provider

Set `LWD_PROVIDER=<name>` and the `claude` wrapper sources `claude-providers/<name>.sh` before exec'ing the CLI. The provider file is just a bash file that exports `ANTHROPIC_BASE_URL`, `ANTHROPIC_AUTH_TOKEN`, model defaults, etc. — claude itself does the rest.

Four providers ship as examples:

- **`deepseek`** — DeepSeek's Anthropic-compatible API. Requires `DEEPSEEK_API_KEY` in `.env`.
- **`ollama`** — local Ollama daemon. Use any model the daemon can run (e.g. self-hosted `qwen3.6:35b`), or an Ollama Cloud model like `glm-5.1:cloud` (requires `ollama signin`). No separate key in either case.
- **`openrouter`** — OpenRouter's Anthropic-compatible API. Requires `OPENROUTER_API_KEY` in `.env`; pick a model with `LWD_MODEL` (defaults to `qwen/qwen3.7-max`).
- **`opencode-go`** — OpenCode Go's open-weight models (GLM, Kimi, DeepSeek, Qwen, …) via the local `oc-go-cc` translating proxy, which must already be running (OpenCode Go has no Anthropic-compatible endpoint; the subscription key lives in the proxy's environment). Model routing is the proxy's job, so `LWD_MODEL` is intentionally unused — see the header of `claude-providers/opencode-go.sh`.

Add your own by dropping a `claude-providers/<name>.sh` file alongside them. Provider files may honour `LWD_MODEL` to let you switch models without editing the file. Set `LWD_PROVIDER` and `LWD_MODEL` in `.env` as project defaults, or per-agent in multica; values already in the environment (e.g. set per-agent in multica) take precedence over the global default.

Unknown provider names fail loud rather than silently falling back to Anthropic (which would burn real credits on a typo).

### Switching providers from the CLI

`set-provider` edits the active `LWD_PROVIDER` / `LWD_MODEL` lines in `.env` for you, so you don't have to hand-edit the file to flip the global default. It only touches uncommented assignments — the commented examples stay as documentation — and validates the provider against `claude-providers/` before writing.

```bash
./set-provider                                # show current values + available providers
./set-provider deepseek                       # set LWD_PROVIDER
./set-provider deepseek 'deepseek-v4-pro[1m]' # set provider + model
./set-provider -m glm-5.1:cloud               # set LWD_MODEL only
./set-provider --clear-model                  # drop the model override
./set-provider none                           # clear both — back to real Anthropic
```

An unknown provider fails loud and lists the valid names. Per-agent overrides in multica still win over whatever this writes to `.env`.

## Restart the daemon when idle

`./multica-daemon-restart-when-idle` restarts the daemon once no agent has been working on this machine's runtimes for a while — for the cases where the daemon is up but stops picking up tasks while nothing is in flight.

```bash
nohup ./multica-daemon-restart-when-idle >> logs/daemon-idle-watch.log 2>&1 &
```

It fetches this machine's runtime IDs once at startup from `./multica-daemon status --output json` (the daemon must be reachable for that one call, unless you pass `--runtime-id`), then every 15 seconds lists agents with `multica agent list --output json` and checks only those bound to one of these runtimes. Any agent whose status is `working` / `running` / `pending` counts as busy and resets the idle counter; after 4 consecutive idle checks (about a minute) it restarts the daemon — `systemctl --user restart multica-daemon` when that unit is active or (re)starting, else `./multica-daemon restart` — and exits — rerun it to keep watching. Failed agent-list calls and unrecognized statuses count as busy, so the daemon is only restarted in a state the script understands.

Tuning: `--interval SECONDS`, `--idle-checks N`, `--runtime-id ID` (repeatable override), `--once` (single check, exit 0 when idle / 1 when busy), `--dry-run` (say it would restart instead of restarting).

## Run the daemon under systemd

`systemd/multica-daemon.service` starts the daemon at boot (user unit; needs linger). Keep the unit name: on a CLI self-update the daemon detects `multica-daemon.service` and exits 42, which `RestartForceExitStatus=42` turns into a restart on the new binary. It needs an untracked `daemon.env` (0600, plain `KEY=VALUE`) holding the login-shell secrets the daemon would otherwise inherit, and sources `~/.config/pi/env`; see the comments in the unit.

## devbox3 OOM safety net (root, FOV-2442)

`systemd/host/` holds two root-owned host files (devbox3 has no config repo, so they live here next to the daemon unit):

- `user@1000.service.d/oom.conf` → `/etc/systemd/system/user@1000.service.d/oom.conf`: user manager at `OOMScoreAdjust=-100`, its services at 0 instead of 200, so the kernel no longer kills the manager (and every user service with it) before large processes.
- `earlyoom.default` → `/etc/default/earlyoom`: `--prefer` no longer lists `node|python`, which matched our own agent stack and made earlyoom kill small processes ahead of the real hog.

`bash test/host-oom.test.sh` checks both files (touches nothing on the host).

Apply:

```bash
sudo cp -p /etc/default/earlyoom /etc/default/earlyoom.pre-fov2442
sudo install -D -m 0644 systemd/host/user@1000.service.d/oom.conf /etc/systemd/system/user@1000.service.d/oom.conf
sudo install -D -m 0644 systemd/host/earlyoom.default /etc/default/earlyoom
sudo systemctl daemon-reload
sudo systemctl restart earlyoom
```

The drop-in fully applies at the next boot. Until then, lower the live values with `choom`: the manager to -100, and its service processes at 200 to 0. Any user service started or restarted before the reboot (including the multica daemon's idle restart) still gets 200. On 2026-11-08 those were `multica-daemon.service` (the daemon, its children and the `multica-sbx` python3 workers), `dbus.service`, `syncthing.service`, `runq-day.service` and `quota-page.service`. `meridian.service` sets `OOMScoreAdjust=100` itself and stays at 100 on purpose (earlyoom's SIGTERM restarts it; see its unit).

Verify after apply, and again after the reboot:

```bash
journalctl -u earlyoom -b | grep -m1 -- --prefer          # the new --prefer
cat /proc/$(systemctl show -p MainPID --value user@1000.service)/oom_score_adj   # -100
for f in /proc/[0-9]*/oom_score_adj; do echo "$(cat $f 2>/dev/null) ${f%/oom_score_adj}"; done \
  | awk '$1==200||$1==-100' | sort | uniq -c -w4      # count at 200 (0 after reboot) and at -100
```

After the reboot, anything at -100 other than the manager inherited it from a fork; list them with `ps -o pid,comm,cgroup` and decide case by case.

Rollback:

```bash
sudo rm /etc/systemd/system/user@1000.service.d/oom.conf
sudo cp -p /etc/default/earlyoom.pre-fov2442 /etc/default/earlyoom
sudo systemctl daemon-reload
sudo systemctl restart earlyoom
```

The live manager stays at -100 until the reboot; to revert it now: `sudo choom -n 100 -p $(systemctl show -p MainPID --value user@1000.service)`.
