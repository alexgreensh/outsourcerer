# Lane readme: hand-in (wave 2, 2026-12-11)

## What changed (commit 6393137)

1. **README top replaced** with the readme-top.md block: hero image, 3 badges (version, security,
   license; the 8 others are gone), "Stop being the bottleneck for your own AIs.", three promises,
   "Your first 60 seconds". Old lines 1-67 (hero, "Three things a router can't do", "You talk",
   the 12-bullet list) are replaced. The 12 bullets moved to `docs/what-it-does.md` with the same
   claim fixes, linked from the new top. The draft's `[Install](#install)` link pointed at a heading
   that does not exist; it now points at `#get-it-30-seconds-per-host`.
2. **Mission Control bug fixed.** The section rendered after the closing footer `</div>`. It is now a
   `### Mission Control` subsection at the end of the fleet section, and the README ends at the
   footer. It now tells you to say "open Mission Control" or run `/outsourcerer:mission-control`
   (that command file exists) instead of `outsourcerer mc`, which a plugin install does not put on
   PATH.
3. **Claims cut or reworded** (from theo-answer.md, plus the same class found in the body):
   - "hands each piece to the right model", "picks the right engine", "saves you money and limits",
     "the money saved ... vs your frontier model" (hero, L36, L42, L62, comparison table): replaced by
     "a plan with room", "Shows what you spent: cash and plan limits, per lane".
   - L247 "frontier-grade answer on a budget lane ... never worse than a good default": cut. In its
     place: routing quality is not measured, a bench is on the roadmap, no quality promise until then.
   - L255 "You get better output from the cheap lane", "~Opus-4.8 class": cut. Kept the mechanism
     (per-tier wrappers; the tier table puts GLM-5.2, Hy3 and DeepSeek in `capable`).
   - "recommends the best *value*", "takes the best value" became "recommends one" / "takes the top score".
   - Advisors: "to make the work better" and "Three of them, agreeing, is even better" cut.
   - Fuel gauge: "so you never hit empty" and "The wall stops being a surprise" cut. Kept the mechanism
     with its real number: the conserve line at 50% of the Claude 5-hour window
     (`OSRC_CONSERVE_THRESHOLD`, lib/limits.sh:264-285), plus "how many limit hits this avoids is not
     counted yet".
   - "'Done' means proven" became "'Done' means checked", adding that with no tests the proof says
     "unverified" and a reviewer looks. Checked against lib/proof.sh:327 and :384 (method `none` sets
     `reviewer_required`, stamp "unverified: ...").
   - Capacity claim kept with its number: "3,253 jobs, $14.30 in cash" over five months, one user.
     Matches `theo-evidence/measure-output.txt` lines 1-2 (3253 rows, 2026-07-10 to 2026-12-09, $14.30).
   - Fixed one pre-existing rhetorical question nearby ("Prefer nothing leaves at all?").
4. **outsourcerer.sh line 2** (also the first line of `--help`) now reads: "hands work from your Claude
   Code or Codex session to your other AI tools, supervises it, checks it, keeps the receipt." Same
   line count (18821 before and after).
5. `plugins/outsourcerer/README.md` (4 lines, Mission Control only) now opens with the one-paragraph
   pitch and a link to the project README; its mc line names the slash command first.
6. One CHANGELOG line under "Unreleased" (it already existed).

## Proof

| Command | Result |
|---|---|
| `bash -n outsourcerer.sh` | syntax-ok |
| `wc -l outsourcerer.sh` vs `git show HEAD:...` | 18821 vs 18821 |
| `bash outsourcerer.sh --help \| head -2` | new opener printed |
| `python3 scripts/check_file_size.py` | `file-size: OK (18 changed file(s) checked, limit 1000)` |
| `grep -c "—"` on README, docs/what-it-does.md, plugin README | 0 em-dashes |
| python anchor/link check over README | all `#` anchors and relative links resolve, all `readme-assets/` paths exist |
| grep for `better output\|right model\|right engine\|best value\|saves you\|money saved\|frontier-grade\|Opus-4.8\|make the work better` | no hits in README or docs/what-it-does.md |
| `tail -15 README.md` | file ends at the footer `</div>` |
| grep of tests/ and scripts/ci for README/CHANGELOG/docs reads | no test reads these files, so no suite is affected |

## Not verified

- How GitHub renders the page (no network, no preview). Anchors were checked with a local slug function.
- Which README the plugin marketplace UI shows.
- The "28x high" Tab line and the `$0.002245` sample output were left as they were; I did not re-measure them.
- "$14.30 in cash" counts 41 priced rows; 526 rows carry no cost number (theo-answer.md), so it is the
  recorded cash, not a proven total.
- No conformance or suite run: the only code change is a comment line, and no test reads it.

## Left for later (not in this slice)

- Operator env-var paragraphs in "Run a whole crew" (approve-policy, handover, tick secs, reviewer
  rotation, lean launch) still sit in the README; readme-top.md suggests moving them to docs.
- Other `outsourcerer <verb>` examples (fleet, fanout, plan) still assume the script is on PATH.
- The comparison table is not yet the 6-column one from positioning.md; long sections not trimmed to ~8 lines.
- Code comment outsourcerer.sh:562 still says "~Opus-4.8 class" (brief allowed only the line-2 edit).
- One "Not just a router: ..." phrasing in the crew section is close to the banned pattern; left as is.

## Doctrine worksheet

- **Gate:** no test, check, golden, tolerance or CI/profile file changed.
- **Real work:** 6393137 changes the README, a new docs page, the plugin README, one CHANGELOG line and
  outsourcerer.sh line 2 (`--help` opener). Proof: `bash outsourcerer.sh --help | head -1`, the grep
  and link checks above, `tail README.md`. The READY commit adds this report only.
- **Honesty:** nothing mocked. Every reworded mechanism claim was checked in code (lib/limits.sh,
  lib/proof.sh, commands/mission-control.md). The measured numbers come from the drafts' saved evidence
  output; I did not re-run measure.py against the live ledger.
