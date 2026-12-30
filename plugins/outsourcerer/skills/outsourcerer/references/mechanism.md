# Mechanism reference (how the contract runs under the hood)

The operating manual for you, the orchestrator: setup, provider flags, the tier system, capability
injection, and `session` mode, all driven by the natural-language contract in `SKILL.md`. Power users
who want to type raw commands can read it too, but it is written for the orchestrator first.

## Contents

- Prerequisites & first-time setup
- Step 0, Preflight
- How it works (architecture)
- Providers (offload backend)
- Tier-aware prompt wrapping
- Capability injection (--with)
- Core usage
- Live supervision mode (`session`)
- `session` as the default delegation mode
- External-session claims

## Prerequisites & first-time setup

The skill is self-contained bash, but it drives external tools. **`doctor` reports the status of all of them per provider** (see Step 0 below), so run it first and install only what it flags as missing. Each provider needs only its own row plus bash; the script degrades gracefully and names any missing dependency.

| Dependency | Required for | Install |
|---|---|---|
| **bash** | everything | preinstalled on macOS/Linux (works on macOS's bash 3.2) |
| **Devin CLI + login** | `--provider devin` | Follow the [official Devin CLI installation guide](https://docs.devin.ai/cli), then run `! devin auth login` (interactive browser flow, run it yourself) |
| **`OPENROUTER_API_KEY`** | `--provider cc` / `codex` | add `OPENROUTER_API_KEY=<your-key>` to `~/.env` (sourced at call time; never written into the skill) |
| **claude CLI** | `--provider cc` | Claude Code (`claude` on PATH) |
| **codex CLI + login** | `--provider codex`; also the **PREFERRED, keyless `image` backend** (`gpt-image`) | OpenAI Codex CLI (`codex` on PATH), then `codex login` (interactive, run it yourself) |
| **`agy` (Antigravity CLI)**, PRIMARY, keyless | `gemini-pro` / `gemini-flash` / `gemini-flash-lite` text lane | Follow the [official Antigravity CLI installation and authentication guide](https://antigravity.google/docs/cli/install/), then open Antigravity and sign in once so `agy` inherits your Google login (no API key) |
| **`gemini` CLI + `GEMINI_API_KEY`** | RETIRED as a text vehicle (Antigravity `agy` replaced it — never routed to, `OSRC_GEMINI_VEHICLE=gemini` refuses). `GEMINI_API_KEY` survives ONLY for `image`/nano-banana | `npm install -g @google/gemini-cli` no longer needed for text; key: [aistudio.google.com/apikey](https://aistudio.google.com/apikey) |
| **opencode CLI + OpenCode Go login** | `--provider opencode` | Install per https://opencode.ai/docs (`brew install opencode` — or `brew install anomalyco/tap/opencode-v2` — or `npm i -g @opencode/cli@latest`; the old `opencode-ai/tap/opencode` formula is 0.x and the `opencode-ai` npm package is 1.x, both predate the 2.x policies layer), then `opencode auth login` and choose **OpenCode Go** (paid or unproven models ask first, or require `--spend-ok` in scripts). Some Go models are region-restricted: select Global at the console's Privacy > Regions settings if a run refuses with that message |
| **jq** | `parity`, `image` (gemini/OpenRouter backends) | `brew install jq` (macOS) / `apt install jq` (Linux) |
| **tmux** | `session` + interactive OR launchers | `brew install tmux` / `apt install tmux` |

The skill ships as a Claude Code plugin; per-host install paths (Devin, Antigravity, Codex, Hermes) are in `second-opinion-and-parity.md`.

## Step 0, Preflight (run once per session)

```
${CLAUDE_PLUGIN_ROOT}/skills/outsourcerer/scripts/outsourcerer.sh doctor
```

If it reports **NOT logged in**, tell the user to run it themselves (browser auth):

```
! devin auth login
```

The login is an interactive browser flow, so the user runs it, not you.

## How it works (architecture)

Claude stays the **orchestrator**. When you would otherwise spawn Task/subagents, delegate instead.
Two shapes of parallelism, both first-class:

1. **Intra-session fan-out**, hand one well-scoped task to a single invocation and tell it to *use
   parallel subagents*. Devin fans out its own subagents (`run_subagent`); a `cc`/`codex` session can
   drive its Task tool. One bootstrap, N internal workers, one synthesized result.
2. **Inter-session fan-out (`fanout`)**, YOU launch N parallel delegations, one per agent/task, each a
   supervised headless job, then collect. True OS parallelism across ANY provider, full repo access,
   one fast bootstrap each. This is how you run a multi-agent skill (e.g. `<your-review-skill>`, a
   review gauntlet) on a cheaper engine, NOT N interactive tmux sessions. See `parallel-and-fanout.md`.

- One-shot delegation uses `devin -p` / `codex exec` / `claude -p` (clean stdout, exit codes, no blocking trust prompt).
- Multi-turn uses `devin -c` (continue), no tmux needed for follow-ups.
- A persistent interactive TUI is available via tmux (opt-in), for genuinely back-and-forth *steering*,
  not for parallelism or tool access (headless already has both, see the mode note in `SKILL.md`).

## Providers (offload backend)

The offload backend is selectable. Put `--provider NAME` before the subcommand, or set
`OUTSOURCERER_PROVIDER`. Delegation commands also accept it after the subcommand, but factory
commands have their own parsers: use `task add ... --provider NAME` to persist a worker's lane.
A leading provider flag does not populate that task field. Put `--cloud-ack` before factory
subcommands. Default is `devin`. Usually you pass no `--provider` at
all, because the model alias picks the lane (`SKILL.md`). The table covers the agentic backends; the
gemini, local, tokenrouter, warp, hermes, cline, pi, and opencode lanes are in `lanes-and-models.md`.

| Provider | Engine | Protocol | Inherits | Sandbox | Best for |
|---|---|---|---|---|---|
| `devin` (default) | Devin CLI |, | Devin skills/MCP (via `parity`) | OS sandbox (`research`) | delegated fan-out with Devin's own subagents |
| `cc` | `claude -p` → OpenRouter | Anthropic-compat (1 hop) | **your Claude skills/MCP/Task subagents, free** | none (CC permission modes only) | offload that must use your exact Claude capabilities |
| `codex` | `codex exec` → OpenRouter | native OpenAI Responses API (0 hops) | Codex's AGENTS.md + its MCP | OS sandbox (`--sandbox`) | cleanest tool-calling on cheap OpenAI-native models |
| `droid` | Factory `droid exec` | droid's own | droid's AGENTS.md + the user's `~/.factory/settings.json` (incl. **BYOK customModels**) | `--auto low/medium/high` autonomy levels | users who already live in droid with their own free/cheap API lanes configured |
| `cursor` | `cursor-agent -p` | cursor's own | the user's Cursor rules/AGENTS.md + account models | `--sandbox enabled` (research verb) | users on a Cursor subscription (CLI shares its credit pool) |
| `claudex` | `claude -p` → user's local CLIProxyAPI | Anthropic-compat `/v1/messages` | Claude Code harness UX (strict MCP isolation) | none (CC permission modes) | GPT-5.6 Sol/Terra inside the Claude harness; DETECT-ONLY, see `lanes-and-models.md` |

**Engine lanes (`droid`/`cursor`) pass `-m` through verbatim**: the engine's own catalog (incl.
user-configured BYOK models) decides what a name means; the alias table never rewrites it. No `-m`
= the engine's configured default. Verb mapping: `run` = read-only default, `edit` = `--auto medium`
/ `--force`, `yolo` = `--auto high` / `--force --sandbox disabled`. `--effort` maps natively to
droid's `-r`; advisory on cursor.

**OpenRouter lanes (`cc`/`codex`):** no proxy, no install, OpenRouter natively serves both the
Anthropic Messages API and the OpenAI Responses API. They read `OPENROUTER_API_KEY` from `~/.env`.
When you do **not** pass `-m`, they **escalate through a model chain** on hard failure
(`OR_OFFLOAD_CHAIN`, default: the newest GLM → `deepseek/deepseek-v4-pro`, all
support tool-calling). Pass `-m <openrouter-id>` to pin one model and skip escalation.

```
.../outsourcerer.sh --provider cc    run  "Using subagents, map how auth works across this repo."
.../outsourcerer.sh --provider codex edit "Rename foo() to bar() across src/ and fix call sites."
.../outsourcerer.sh --provider cc    yolo -m z-ai/glm-5.2 "Run the full test suite and summarize failures."
```

**Which to pick:** `codex` when you want the most faithful tool-calling on a cheap OpenAI-native
model (GLM/DeepSeek are tuned for OpenAI function-calling); `cc` when the delegated work needs
*your* Claude skills/MCP/subagents; `devin` when you want Devin's managed fan-out or its sandbox
without touching OpenRouter. `continue`/`session`/`parity` are **Devin-only**, for interactive
OpenRouter sessions use this skill's own `scripts/run-or-model.sh` (cc) or
`scripts/run-or-codex.sh` (codex).

## Tier-aware prompt wrapping (frontier / capable / mid / budget / raw)

Every cc/codex/native dispatch classifies the model into a **tier** and wraps the task in a
tier-appropriate scaffold (a **banner prints the verdict** on every dispatch). Strong models get a
thin wrapper (they bring their own plan); cheap models get a strict work order with a printed plan,
a scope fence, an output contract, and anti-hallucination rules.

- Classification (first hit wins): `--tier` flag / `OUTSOURCERER_TIER` env → alias table →
  cached OpenRouter pricing (`~/.outsourcerer/models.json`, refresh via `models --refresh`) →
  name regex → default `mid`.
- Override per call: `--tier frontier|capable|mid|budget|raw` before the task. `raw` = your prompt
  verbatim (plus the progress-protocol block only). Move price cutoffs with
  `OSRC_TIER_BUDGET_MAX_USD_M` / `OSRC_TIER_MID_MAX_USD_M`.

```
outsourcerer.sh --provider cc run --tier budget -m z-ai/glm-5.2 "grep the repo for TODOs and list them"
outsourcerer.sh run -m opus "design the retry policy"            # frontier wrapper, claude-native
outsourcerer.sh --provider codex run --tier raw -m glm "reply PONG"
```

Every delegated prompt also carries the **OSRC:: progress protocol** (the delegate prints
`OSRC::PROGRESS <n>/<total> …` between steps and ends with `OSRC::DONE <summary>` or
`OSRC::BLOCKED <reason>`). This is how the watchdog and job status know alive/progressing/done/wedged.

## Capability injection (--with), least privilege, per task

Instead of inheriting your whole rig, inject exactly what a task needs:

```
outsourcerer.sh --provider cc run --with skills=recall,repo-forensics "…"   # the WHOLE skill transfers
outsourcerer.sh --provider cc run --with "skills=recall mcp=whatsapp" "…"    # + only that MCP server
outsourcerer.sh --provider cc run --with skills=all "…"                      # every installed skill
```
`skills=` transfers each named skill's FULL directory - `SKILL.md` plus its `references/`,
`scripts/`, and `assets/` (skill names may contain spaces and unicode; `all` expands to every
installed skill). On tool-capable lanes (cc/codex/gemini/claudex/droid/cursor/hermes/warp/
cline, agentic-local) the tree is staged on disk in a unique per-dispatch bundle (never shared or
swapped under a live delegate) with a manifest that accounts every transferred file AND symlink;
symlinks that are absolute, escape the skill dir, or dangle, and special files, refuse the
dispatch outright - tar preserves links verbatim, so even an absolute target that resolves
in-tree in the SOURCE would stage a live path outside the bundle; only RELATIVE links that stay
inside the skill are staged, and every staged link resolves beneath the staged skill root.
On text-only lanes (local chat, tokenrouter) the skill's complete text docs are serialized into
the prompt byte-faithfully (source bytes preserved exactly, including trailing newlines; one
framing newline precedes each END marker) with per-file boundaries and exact byte accounting
against `OSRC_WITH_TEXT_MAX_BYTES` (framing and filenames count; the final
payload is re-measured against the cap); when the complete payload exceeds the cap the dispatch
DIES with the precise reason - no truncation - and scripts/assets are called out as NOT
TRANSFERRED instead of silently dropped. On the Devin lane the tree is linked into the Devin skills home before
dispatch, scoped per dispatch: links from earlier grants that are not in the current one are
removed, so the skills home holds exactly what the prompt claims. EVERY Devin dispatch - with or without
--with - takes a skills-home lock (mkdir-based, held from prepare until the synchronous delegate
run ends) and runs with the home scoped to exactly its grant set, so an ungranted run never
inherits a previous dispatch's links and two grant sets never overlap on the shared home. The
lock is shared BY GRANT SET: a dispatch whose set matches the live holders' joins at once without
touching the home (every ungranted run has the empty set, so Devin fanouts run in parallel); a
different set waits until the last holder leaves, prints which pid it is waiting on, and has the
bg watchdog's soft clocks paused while it queues (the hard timeout still counts from launch;
the wait itself is bounded by `OSRC_DEVIN_LOCK_WAIT_MAX`, default 1800s). A queued different set
blocks new same-set joiners, so it cannot be starved. Dead holders are pruned by pid. The stale-link prune validates every marker line with the same grant
name rules before acting on it - an attacker-written line like `../../victim` is ignored with a
stderr note, so the marker can never point a deletion outside the skills home. Skill trees whose
file or directory names contain control characters (CR/LF/TAB) are refused at every staging
point, and control characters in a skill NAME are rejected at --with validation (tokenizers split
on them and line-oriented manifests and prompt boundaries cannot represent them). Malformed comma
lists FAIL at validation instead of being repaired: a leading, trailing, or adjacent comma, or a
whitespace-only member, names nothing and is never silently dropped.
A requested capability that cannot resolve FAILS the dispatch on every lane (bundle, text,
inline, and Devin) - the delegate never runs while its prompt claims a grant that did not
arrive, and a skill that cannot be staged is announced on stderr. That includes `skills=all`
expanding to NOTHING (no skills in any searched home): the dispatch fails naming the empty
grant rather than silently becoming a no-grant run, and a bundle refused for a missing member
removes its just-built partial root before dying.
`mcp=` (Claude CLI lanes only: cc native, claudex, cc/OpenRouter) generates a filtered
`--mcp-config` exposing ONLY the named servers (`--strict-mcp-config`). Repeated mcp= specs
(`--with mcp=a --with mcp=b`, or `mcp=a mcp=b` in one string) COMBINE into one requested set
(deduped, exact names) - never last-spec-wins - and every requested server is verified present in
the generated config BEFORE launch: an absent name in ANY spec, a missing ~/.claude.json, or a
missing jq all fail the dispatch rather than launching without the grant.
On any other lane `mcp=` fails loudly at dispatch rather than being silently ignored. Pass repeated `--with` or one quoted
`--with "skills=… mcp=…"`.

## Core usage

Read-only fan-out (exploration, code reading), permission `auto`:
```
.../outsourcerer.sh run "Using parallel subagents, map how auth works across this repo and report each module's role."
```

Research that must **RUN tools** (the recall/`brain` binary, scripts, CLIs), `research`:
```
.../outsourcerer.sh research "Using parallel subagents AND the recall binary, find how we added the codex provider before; cite session IDs."
```
**Why a separate command:** Devin's `auto` mode auto-approves only *read-only* tools and **blocks executing an external binary**, so under `run`, a delegated agent silently can't run recall/scripts (you get "non-interactive shell rejected exec"). The CLI has **no read-only-exec mode**, `--help` lists `smart`, but the binary rejects it. So `research` runs **`autonomous --sandbox`**: it can exec tools, but inside an OS-level sandbox (macOS seatbelt / Linux bwrap+seccomp) that enforces the granted Read/Write scopes, far tighter blast radius than blanket auto-approve. `--sandbox` is a Research Preview; if a run dies on a scope denial, fall back to `yolo` (`dangerous`, no sandbox). Use for trusted recall/code research where the agent needs to actually invoke tools.

Tasks that modify files (bulk edits, refactors), permission `accept-edits`:
```
.../outsourcerer.sh edit "Using subagents, rename foo() to bar() across src/ and update all call sites and tests."
```

Continue the same Devin conversation (follow-up turn):
```
.../outsourcerer.sh continue "Now also update the docs to match."
```

Pick a different model for a single call (flexible, overrides the default):
```
.../outsourcerer.sh run -m deepseek-v4-pro "..."
.../outsourcerer.sh edit -m sonnet "..."              # claude-native lane: no cash, spends Claude plan limits
```

**Switch models mid-conversation.** `continue -m MODEL` swaps the model on an in-flight Devin conversation **with full context preserved**: the new model sees everything the prior one did. `continue` always runs on Devin, so `-m` takes a Devin model id. Start a probe on a free model, then escalate one hard turn to a premium model without losing state:
```
.../outsourcerer.sh run "Map the failure across these modules using subagents."
.../outsourcerer.sh continue -m <premium Devin id from `models`> "Now write the fix for the trickiest module."   # premium turn
.../outsourcerer.sh continue -m glm-5.2 "Apply the same pattern to the rest."                    # back to free
```
(For the interactive TUI, switch live with `session model`, see below.)

`yolo` (permission `dangerous`, auto-approves ALL tools) exists for trusted autonomous runs, use sparingly and only when the user asks.

**Always cd into the target project first** so Devin has the right repo context; the script runs in `$PWD`.

## Live supervision mode (`session`, tmux)

**This is the orchestrator's feedback loop, not a spectator mode.** `session` lets YOU (Claude, the orchestrator) watch a delegate's actual work as it happens and steer it mid-flight: `session read` captures what the model is doing right now, `session send` course-corrects or answers its question, `session model` swaps its model, `session stop` ends it. Headless `run`/`bg`/`fanout` fire-and-forget, so they only ever surface progress markers or a final result, you never get to catch a wrong turn early or unblock a stuck delegate in the moment. That read→steer→read loop is precisely what headless delegations miss.

**When to prefer it over headless:** long, complex, exploratory, or high-stakes delegations where an early correction saves a whole wasted run, or where the delegate is likely to need a clarifying answer. For short, well-scoped, obviously-correct work, headless is cheaper and fine.

**tmux is used by the `session` subcommand ONLY** (`run`/`research`/`edit`/`continue` are plain `devin -p`/`-c`, no tmux), and on Windows `session` runs through the winpty broker instead (see `jobs-and-safety.md`, Windows). Provider-aware, and **the alias picks the lane**: `session start -m terra` (or sol/luna/gpt-5.x) starts native codex, `-m opus`/`-m fable` starts native claude, `-m gemini-pro` starts gemini, with no `--provider` needed. Open-weight ids (glm/deepseek/kimi) stay on Devin, the default. `--provider` only forces a lane against the alias.

**Separate tasks get separate sessions.** The tmux session name is derived from the working directory, so a `session start` in one repo can never clobber a concurrent live session in another (each `start` kills only its own name). `read`/`send`/`model`/`stop` run from the same `$PWD` and resolve the same session automatically. To run two isolated sessions in ONE directory, set `OUTSOURCERER_TMUX=<name>` explicitly for each. (`-p` modes were always isolated, each call is its own process.)
```
.../outsourcerer.sh session start [-m MODEL] ["<task>"]   # sends the task once the prompt is ready (rc 1 if it did not land); launches the model's native TUI in $PWD (alias picks the lane; devin default; trust gate skipped)
.../outsourcerer.sh session read               # capture current pane (wait ~8s after start)
.../outsourcerer.sh session send "your prompt"
.../outsourcerer.sh session read               # read the response
.../outsourcerer.sh session model [NAME]       # switch model live (drives the TUI's opt+m picker)
.../outsourcerer.sh session stop               # tear down
```
`session model deepseek` filters the picker and confirms; `session read` then shows the new model in the footer (e.g. `✓ Model set to DeepSeek V4 Pro`). With no NAME it just opens the picker for manual select.

**Why tmux and not ACP?** Devin also ships `devin acp` (an Agent Client Protocol server over stdio, with `--agent-type review|summarizer`), a robust machine protocol, but using it means *building an ACP client* (handshake, sessions, permission callbacks). tmux needs zero protocol code and can drive TUI-only affordances like `opt+m`. For anything fire-and-forget, the non-interactive `-p`/`-c` path beats both. Use ACP only if this graduates into a real hosted integration.

### `session` as the default delegation mode

Reach for `session` first, not `bg`. It is a persistent interactive TUI you drive programmatically, and
you act as the user toward each delegate: `session read` shows its actual work as it happens,
`session send "…"` steers it mid-flight (including answering an approval prompt so the delegate doesn't
stall), `session model <name>` switches its model, `session stop` ends it.

Why it is the default: a headless `bg`/`fanout` delegate that hits an approval wall goes
`permission-blocked` and dies unseen, or stalls silently. A session lets you see it and steer past.
Default to `session` for any delegation that mutates, is long, complex, or exploratory, or could hit an
approval prompt. Use headless `bg`/`fanout` only when a session is not viable (a non-interactive, CI, or
detached caller that cannot drive a TUI, or a wide fan-out of many independent one-shot jobs) and say
so. If you catch yourself writing the work yourself, or running a one-shot where a session someone can
drive would fit, switch to a session. It runs on tmux on Mac/Linux and on the winpty
broker on Windows Git Bash. Job states and supervision: `jobs-and-safety.md`.

**Fable-pin.** A claude-native session launched on Fable can fall back to Opus. Watch the running model
(`session read`, or the built-in footer observer that feeds `bearings` and the heartbeat) and flip it back
when it drifts: `session model fable` drives Claude Code's picker and re-pins Fable for that session only
(footer-verified, never touching the global default). The picker only opens between turns, so run the
flip while the session is idle, which is when you notice drift anyway; a mid-turn attempt declines
cleanly and you retry. The heartbeat only reports cc drift: it wakes you rather than typing into the
session, so it can never interrupt an in-flight turn.

### When a send or a move is left unfinished

- **A queued message that may already have been sent** is held, never typed twice. The notice prints the ticket: `session queue <session> <ticket> resend` queues it again, `drop` archives it.
- **A session that hit its plan limit has one owner at a time**: the watcher that continues it, or the move to another lane. If a move was cut off, `session recover <id>` shows both sessions and frees the claim once both are proven gone. If you checked yourself that the replacement is not running, add `--checked`. A running replacement always refuses.

### External-session claims

`session claim <external-id> <tmux-pane>` prints a secret claim token. For a later, separate CLI invocation, pass it as `OSRC_SESSION_CLAIM_TOKEN` to `session reply` or `session release`. Set `OSRC_CONTROLLER_ID` to a durable controller identity when commands are driven outside tmux; inside tmux, the controlling tmux session is used automatically. The controller ID and token must both match the claim record. Without either durable source, the token is the capability, protected by the 0700 state directory and 0600 claim record boundary. Do not place the token in logs or shared shell history.
