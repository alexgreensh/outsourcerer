# Model Advisory (`advise`)

The `advise` subcommand answers "which model should I use for this task?" with **data, not
guesses**. It classifies the task, scores every known model against live benchmark data, and
recommends the best value model that meets the capability threshold.

## Contents

- Usage
- [Measure whether sharing helps](#measure-whether-sharing-helps)
- How it works (classification, scoring, recommendation, graceful degradation)
- Data source
- Output format
- Relationship to other subcommands
- Limitations
- How `advise` fits the orchestrator

## Usage

```
outsourcerer.sh advise [--refresh] [--json] [--effort LEVEL] "<task prompt>"
```

- `--refresh`: pull fresh benchmark data from the OpenRouter benchmarks API before scoring.
  Needs `OPENROUTER_API_KEY` in `~/.env`. Without this flag, uses cached benchmarks
  (`~/.outsourcerer/benchmarks.json`), or falls back to tier proxy scores if no cache exists.
- `--json`: emit machine-readable JSON instead of the human-readable table. Piped to `jq` for
  script integration.
- `--effort`: include `minimal|low|medium|high|xhigh|max|none` in selection. Hard tasks default
  to `high`; other tasks default to `medium`. `max` requests frontier selection.
- The task prompt is the work you want to do, in natural language. The classifier reads it to
  determine the task category.

## How it works

### 1. Task classification (keyword-based)

The prompt is lowercased and matched against pipe-separated keyword phrases for five categories.
The category with the most distinct keyword hits wins. Ties break: code > reasoning > agentic >
creative > simple. Default (no keyword hits): simple.

**Task-shape rule (blended).** Before the tally, a prompt with at least one `code` hit AND two or
more `agentic` hits classifies as **agentic**. "Edit X to fix the bug, run the test suite, verify"
describes multi-step tool use (edit, run, observe, iterate), not one code operation, so it is scored
on `agentic_index`; otherwise a 2:2 tie goes to code and a reasoning-heavy model floats to #1 for a
job that is all about turning tools quickly. The agentic
keyword list carries the edit-run-verify signals for this: `run the tests`, `run the test suite`,
`run tests`, `make the tests pass`, `verify the fix`, `iterate until`, `edit and run`,
`fix and verify`, `then verify`.

| Category | Keywords (sample) | Benchmark field | Threshold |
|---|---|---|---|
| code | function, class method, bug, fix, refactor, implement, compile, error, stack trace, debug, unit test, api endpoint, sql query, regex, algorithm, code review, pull request, merge conflict, lint, docker, kubernetes | `coding_index` | 60 |
| reasoning | analyze, compare, evaluate, assess, critique, reason, prove, derive, tradeoff, implication, consequence, strategy, architect, design system, decision, justify, deduce, infer, mathematical, proof, logical | `intelligence_index` | 45 |
| agentic | agent, tool use, tool call, multi-step, autonomous, execute command, run shell, file system, web search, browser, orchestrat, workflow, pipeline, subagent, delegate, parallel, fanout, run the tests, run the test suite, make the tests pass, verify the fix, iterate until, edit and run, fix and verify | `agentic_index` | 35 |
| creative | write a story, write a blog, write an article, essay, creative, generate content, copywriting, headline, tagline, brand voice, narrative, storytelling, poem, screenplay, dialogue | `intelligence_index` | 45 |
| simple | (no keyword hits) | `intelligence_index` | 0 (no floor) |

The threshold is the minimum benchmark score a model must have to be recommended. Models below
the threshold are listed but marked "below threshold" and excluded from the recommendation.

### 2. Scoring (value ratio)

For each model in the alias table (`OSRC_MODEL_TABLE`), the advisory:

1. Looks up the model in the benchmark data by resolved ID. Native subscription models
   (fable/opus/sonnet/haiku/sol/terra/luna/gpt-5.5/gemini-pro/gemini-flash/glm-5.2) are mapped
   to their OpenRouter benchmark permaslug prefix via `_NATIVE_BENCH_MAP`, because their
   resolved IDs don't appear directly in the OR catalog.
2. Extracts the relevant benchmark score (coding_index for code tasks, agentic_index for
   agentic tasks, intelligence_index for everything else) and pricing (prompt + completion
   per token). When the feed carries no usable value for that index, the task is scored on
   `coding_agent_index`, else `intelligence_index` (threshold 45, their scale), and the output
   says so (`scored on:`; JSON `score_field` vs `score_field_wanted`). On such a substitute index
   a tier stand-in never outranks a measured model. A pick with no benchmark data at all is
   labelled as such (`recommendation.measured: false`).
3. Applies the task difficulty, requested effort, capability tier, and local outcome history to
   the benchmark score. History comes from real checks (task checks, `land`, loops): passed or failed
   counts for the model that ran, a timeout or missing tool counts for nobody.
   For this task class, the model on its lane needs **3 verified results in 90 days**.
   Otherwise the lane needs 3 across its models. Below that, quality stays unchanged.
   Each run counts once, using its latest pass, failure or [eligible revert](outcomes.md).
   This repo takes priority with at least 3 results weighing at least 2.5 after decay.
   Otherwise all repos count. Weight halves every 60 days. Three fresh results carry
   3/11 of the estimate alongside 8 prior results at a 70% pass rate. The adjustment is capped at ±20%.

   The history line shows actual counts and the signed change to quality. JSON also gives
   weighted counts under `history`. The lane shown there supplied the score, even if cost
   routing later changes lanes. `availability` counts provider errors in the last 24 hours
   on the lane recommended after routing.

   Capable models receive a value preference; explicit frontier requirements
   outweigh every adjustment. **Kimi K3's near-frontier adjustment (+20) is reasoning-shaped only:**
   it applies to a `hard` task in the `reasoning` category, never to `code`/`agentic` work. Kimi's
   edge is deep analysis; its long pure-reasoning bursts are the wrong shape for edit-run-verify,
   where they produce long stretches with no file writes.
4. Calculates the **value ratio** = score / max(cost_per_m_input, 0.01). Free models (cost=0)
   are floored to $0.01/M so they rank high but don't dominate infinitely.
5. Subscription lanes (cx/cc/dv/gm) have their price set to $0 BEFORE the value ratio
   calculation, because the user pays plan limits, not per-token. This ensures subscription
   models rank by capability, not by their OpenRouter list price. A lane that bills per use here
   (API key, redirected base URL, custom Codex `model_provider`, a Devin model the cached catalog
   does not tag Free) is treated as cash, not as a plan.

### 3. Recommendation

The recommendation is the capable-tier model with the best value ratio among models meeting the
threshold. A frontier is selected when effort is `max` or the task explicitly requires frontier
handling. If neither preferred cohort clears the threshold, selection falls back to the best
qualifying subscription or paid candidate, then the highest score overall.

**A plan you already pay for beats pay-per-use cash.** Any qualifying model on a plan lane wins
over every cash one, however cheap, because its marginal cost is $0. Among plan models the lowest
list-price cost per task wins (the lightest draw on your limits). `OSRC_ADVISE_PLAN_FIRST=0`
turns the rule off and ranks plans at list price against cash. A plan lane at its usage limit is
dropped before ranking, so the rule never sends work to an exhausted plan.

**Variant preference (cheaper capable variant within a family).** Devin ships families as
effort/size variants (`glm-5-3-high`, `glm-5-3-flash-high`, `deepseek-v4-pro-max`). When two
variants of ONE family both clear the threshold, the lighter one is recommended: a light member
(`flash`/`lightning`/`mini`/`lite`) always beats a full-size one, and within that the effort rung
closest to the requested `--effort` wins (so at `--effort high`, `glm-5.3-flash-high` beats
`glm-5.3-high`, and beats bare `glm-5.3-flash`). Heavier siblings stay listed as
`OK (lighter sibling preferred)` and, in `--json`, carry `lighter_sibling_preferred: true` and
leave the shortlist's top group. This is a shape rule, never a price (prices rot); on plan lanes
the cost column is a flat "plan limits", so this weight is also the tiebreak between candidates
with identical value ratios (proxy scores tie constantly). Off at `--effort max`, when the task requires the frontier, or with
`OSRC_ADVISE_VARIANT_PREF=0`.

Devin's GLM-5.3 family is in the table with Devin's real ids: `glm-5.3`/`glm-5-3` -> `glm-5-3`,
`glm-5.3-high` -> `glm-5-3-high`, `glm-5.3-flash` -> `glm-5-3-flash`, `glm-5.3-flash-high` ->
`glm-5-3-flash-high` (all `dv`, capable). Their benchmark mapping points at `z-ai/glm-5.3` /
`z-ai/glm-5.3-flash`; until OpenRouter lists them they score via the tier proxy like kimi/swe, and
`advise --refresh` picks up real scores the day they appear.

### 4. Graceful degradation

| Tier | Data available | Behavior |
|---|---|---|
| 1 | OR benchmarks cache (`~/.outsourcerer/benchmarks.json`) | Real scores + real pricing. Most accurate. |
| 2 | OR models cache (`~/.outsourcerer/models.json`) only | Tier proxy scores + real pricing. Rough but usable. |
| 3 | No caches at all | Tier proxy scores only, labelled "no benchmark data". Coarse but always works. |

Tier proxy scores: frontier=55, capable=50, mid=40, budget=30. These are rough capability
estimates based on the model's tier classification, not real benchmarks. Run `advise --refresh`
to get to tier 1.

## Data source

The OpenRouter benchmarks API (`/api/v1/benchmarks`), sourced from Artificial Analysis
(artificialanalysis.ai). Returns `intelligence_index`, `coding_index`, `agentic_index`, and
pricing for ~100 models. Updated daily. Needs `OPENROUTER_API_KEY` in `~/.env`.

No other data sources in v1. The OR benchmarks API covers all models in the alias table, is
fresh (daily), and requires no additional dependencies. LMArena Elo scores and CloudPrice
cross-referencing are deferred to v2.

## Output format

### Human-readable (default)

```
== outsourcerer advise ==
   task: refactor the authentication module to use JWT tokens
   category: code
   difficulty: normal
   effort: medium
   scoring by: coding_index (threshold: 60)
   benchmark data: live (OpenRouter, 2026-07-14T12:00:13.353Z)

--- recommendation ---
   model: glm-5.2 (glm-5.2)
   lane:  dv
   why:   best capable-tier value (meets code threshold 60, effort medium)

--- all candidates (sorted by value ratio, >> = recommended) ---
>> glm-5.2          glm-5.2                      lane=dv  score=76.8  $/M=plan limits    ratio=7680.00 OK
   sol              gpt-5.6-sol                  lane=cx  score=77.4  $/M=plan limits    ratio=7740.00 OK
   ...

Run with:  outsourcerer.sh run -m glm-5.2 --effort medium "refactor the authentication module to use JWT tokens"
Override:  outsourcerer.sh run -m <any-model> --effort medium "..."   (you know better, pick your own)
```

### JSON (`--json`)

```json
{
  "task": "refactor the authentication module to use JWT tokens",
  "category": "code",
  "difficulty": "normal",
  "effort": "medium",
  "score_field": "coding_index",
  "threshold": "60",
  "recommendation": {
    "alias": "glm-5.2",
    "model": "glm-5.2",
    "lane": "dv",
    "tier": "capable",
    "reason": "best capable-tier value (meets code threshold 60, effort medium)"
  },
  "benchmark_data_available": true
}
```

## Relationship to other subcommands

| Subcommand | Question it answers |
|---|---|
| `advise` | "Which model should I use for THIS task?" (data-backed, task-aware) |
| `suggest` | "What's cheap or free right now?" (price/availability only, no quality scoring) |
| `estimate` | "What will this cost across the chain?" (cost quote table) |
| `models` | "What's live on Devin right now?" (live catalog) |

Use `advise` when you want a recommendation with reasoning. Use `suggest` when you just want
the cheapest option. Use `estimate` when you already know the model and want a cost quote.

## Limitations (v1)

- **Keyword classification, not ML**: handles 90% of cases well but misses subtle distinctions
  (e.g. "write a test" is code not creative). Acceptable for v1, an ML classifier would add
  latency and cost for marginal gains.
- **No output check**: `advise` recommends a model but doesn't verify the output was good
  enough. When a machine check exists, `loop escalate` does that: cheap model first, a stronger
  tier only when the check keeps failing (`loops.md`).
- **Single data source**: OR benchmarks only. Multi-source (LMArena, CloudPrice) deferred to v2.
- **Subscription lane cost is qualitative**: subscription models (cx/cc/dv/gm) show "$0 (plan)"
  because the user pays plan limits, not per-token. The value ratio treats them as free, which
  is correct for the user's wallet but doesn't account for plan-limit exhaustion.
- **Tier proxy is calibrated on `intelligence_index`**: an unbenchmarked `capable` model scores a
  proxy of 50, which exceeds a benchmarked capable model's REAL `agentic_index` (glm-5.2: 43.1).
  On agentic tasks, unbenchmarked capable models therefore outrank benchmarked ones. A field-aware
  proxy is the fix; until then, `advise --refresh` (more live rows) narrows the gap.

## Measure whether sharing helps

`outsourcerer bench sharing` previews the experiment for free. The result is advice.
[Plans and fanout](parallel-and-fanout.md#share-findings-across-different-tasks) decide
sharing separately. Their defaults do not affect the experiment.

```bash
outsourcerer bench sharing
outsourcerer bench sharing --kind map --seed 1229 --run --budget 108
outsourcerer bench sharing --resume ID
outsourcerer bench sharing --resume ID --run --budget 120
outsourcerer bench sharing --cancel ID
```

The smallest comparison covers **one kind, 27 groups, 108 dispatches**. At an assumed
30 seconds per call in pairs, allow about **27 minutes**. All four kinds take **432
dispatches**, under **2 hours**. Quota percentages depend on the plan and actual usage.
Each call uses the normal read-only `run -m gpt-5.6-luna --effort low` route with a
90-second deadline. Spend, cap and cloud checks still apply. Use `--cap 'weekly<=40'`
to add a plan limit. Supply `--spend-ok` or `--cloud-ack` only if you intend that consent.

**Budget counts dispatches across the whole run.** Each group reserves four before
launch. Two workers draft in parallel, then each checks a final answer. Reading claims
happens inside the second call. No extra calls are available for sharing. The three arms
use the same tasks and limits. Solo keeps drafts private, sharing passes posted facts
between rounds, and no-goal also omits the plan goal from both briefs.

Pick `--kind map` for router handlers, `bugs` for two timer errors, `port` for signed
division across two consumers, or `unrelated` for independent examples. Each kind has
three fixed variants, each run three times per arm. The seed shuffles the groups. The run stores order, reservations,
integer answers, claims and counts under `$OSRC_HOME/bench/sharing/ID/run.json`.
Resume preserves the seed and completed groups. After a crash or failed dispatch the
unscored reservation still counts. Raise the cumulative ceiling to retry that group.
Cancellation stops the run permanently. Resume without `--run` only displays results.

**Verdict per kind and sharing arm.** Compare the same variant and round against solo,
nine pairs in all. Fewer pairs or an unreadable answer gives “not enough to tell”. Each worker solves
one case by getting both the intermediate value and downstream result right. A spread
counts when a worker changes its draft to a peer's wrong value for the same key and
computes the matching downstream result. This measures observed adoption. Coincidence
is possible. The report also counts all wrong claims shown.

At least one finding must be shown. Extra solves must outnumber spreads. For a tie
in solves, require zero spreads and at least **20% fewer total worker milliseconds**
across both calls, including reading. Either result must also hold pair by pair (a
one-sided sign test at 5%: five pairs better and none worse passes, four could be luck). Timing can vary with provider load and does
not measure cash or token savings. Otherwise sharing stays off.

## How `advise` fits the orchestrator

When the user hasn't named a model, **always run `advise`**: it classifies the task, takes reasoning effort as a selection input, pulls live benchmark scores, and returns the best capable-tier value that clears the bar unless the work requires a frontier. The candidate pool is the curated table plus every benchmarked model in the live OpenRouter catalog, so a brand-new model is recommendable on merit the day it appears, no manual list update. The winning model then runs on its **cheapest available lane** across every provider that serves it (a free/plan lane you already pay for beats a per-token cash lane; the model itself is never downgraded), set `OSRC_ADVISE_ROUTER=0` to keep it on the ranked lane. This is the model-selection brain in **every** mode; the mode only decides whether you ask first (autopilot: take the winner + proceed; ask-first/hybrid: present it and wait). Cheap ≠ dumb: `glm`/`deepseek`/`kimi` are `capable` tier (frontier capability, budget price) and get flagship-grade prompting. Tiers: `effort-and-tiers.md`.
