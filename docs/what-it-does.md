# What you can ask Outsourcerer to do

Moved here from the top of the [README](../README.md) so the README leads with the pitch. You ask in
plain language; the commands in backticks are the ones it runs for you.

- **Run a whole build as a plan.** Advisors plan it, a worker builds it, another model reviews it, and it merges when your tests pass on the result. With no tests set up it says "unverified" and a reviewer looks. Survives crashes and restarts. *(See "Big jobs that outlive the chat" in the README.)*
- **Run agents in parallel.** Fan out a multi-agent sweep (a QA pass, a per-module review, N reviewers) across any backend at once with `fanout`, watch them live, and collect every finding into one file.
- **Convene advisors.** Have several models review a plan or a diff in parallel, and proceed only when they agree.
- **Bring your setup along.** Hand the job your skills (`--with skills=x`, or `all`) and the delegate works with the whole skill (docs, references, scripts) on tool-capable harnesses; text-only lanes get the complete docs with executables marked NOT TRANSFERRED. MCP servers on request (`--with mcp=`), on the Claude lanes, verified present before launch.
- **Loop it until it's green.** Try, check, try again on a cheap model, with *your* tests deciding when it's done. *(See "Loops" in the README.)*
- **Offload the grind.** Repo mapping, mechanical refactors, running the test suite, big searches, on a plan that still has room.
- **Generate images.** GPT-image first on your Codex plan (keyless, no API credits), then nano-banana or an OpenRouter image model. The README illustrations were rendered this way.
- **Review anything visual.** Screenshots, UI, design, handed to Gemini, keyless on your Antigravity login.
- **Run it on your own machine.** A local model on Ollama or LM Studio runs the job on your hardware: `$0` cash, private. *(See "Run it on your own machine" in the README.)*
- **Find the cheap seats.** Ask what's free or cheap right now across your platforms (`suggest`). It reads each catalog live, so a new free model on Devin or OpenRouter shows up on its own.
- **See what you spent.** The **Tab** shows cash spent and plan limits used, per lane.
- **Ban a model for good.** `exclude add fable` and it is never picked again, by you or by the router. (It can't see a model an engine picks silently on its own.)
