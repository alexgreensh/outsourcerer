# Give one worker a login

Use `--with env=NAME` before the task text. Export the variable in your shell first. Give the worker only the names it needs.

```bash
outsourcerer.sh run --with env=GH_TOKEN "Read the open issues"
outsourcerer.sh bg edit --with env=GH_TOKEN,NPM_TOKEN "Update the private dependency"
outsourcerer.sh status JOB_ID
outsourcerer.sh task add "Check private packages" --with env=NPM_TOKEN
outsourcerer.sh loop verify --with env=NPM_TOKEN --check 'npm test' "Fix the failing test"
outsourcerer.sh --provider codex session start --with env=AWS_PROFILE
```

**An unsandboxed worker still runs as you.** It can read login files in `~/.aws` and `~/.ssh`, use a keyring such as GitHub CLI's, or load secrets through its own configuration. A worker can also print or save anything you grant it. Use a separate account or isolated VM when the worker must have no access to your files.

## What travels with the job

- By default the launcher removes credential names such as `*_KEY`, `*_SECRET`, `*_TOKEN`, `*_PASS` and `*_COOKIE`, known login pointers such as `SSH_AUTH_SOCK`, and values matching the cloud gate's secret patterns, including passwords in URLs. Ordinary settings such as PATH, locale, compiler flags and proxies without passwords pass through. A line on stderr names the variables withheld.
- Use commas without spaces or repeat `--with env=...`. Give skills and MCP servers their own `--with` flags. A name grants an existing variable. It cannot create a missing value. An existing tmux server may have a different environment from the shell that started the job.
- Background jobs record the requested names in `meta.json`. Use `status JOB_ID` or `status --json JOB_ID` (`env_grant`). A retry, fallback, session relaunch or resume uses the names with the values available at launch. A fallback chooses its own lane login. Other jobs and sibling plan tasks get no copy.
- Fanout shares the command's grant across its workers. A loop shares it with its attempts and acceptance checks. Second opinion shares it with the comparison workers and judge. A review sent to an existing session uses that session's environment.
- To opt out for one invocation, use `outsourcerer.sh run --with unfiltered-environment=yes "task"`. **This gives the worker all ambient logins.** The receipt says OFF. Internal job consent stays private and lane-specific cleanup still runs. Resume and interactive relaunch turn filtering back on. Stored tasks and loops accept named grants only.
- If the filter, Python 3, or its rules are unavailable, the worker cannot start. Repair the install or fix the private settings file. No command needs a secret value on its command line.

## Set a standing grant yourself

Edit `${XDG_CONFIG_HOME:-$HOME/.config}/outsourcerer/keycards.json` outside any checkout. Use an absolute config path and a private, regular file you own (`chmod 600` on macOS and Linux). There is no project settings file that can grant access.

```json
{
  "user": ["EXAMPLE_TOKEN"],
  "repos": {
    "/absolute/path/to/one/repo": ["NPM_TOKEN"]
  }
}
```

The `user` list applies to every worker. Each `repos` entry covers the physical directory and its children. A new worktree outside that directory needs its own path or an explicit grant. Remove a name to revoke future access. A running process keeps its existing environment.

## Which login a worker keeps

The policy lives in [keycard.py](../scripts/lib/keycard.py). These references identify the launcher behavior. CLI-specific key names are compatibility allowances, and a particular CLI build may use its own sign-in store instead.

| Worker | Login source and code |
| --- | --- |
| Codex, including images | `OPENAI_API_KEY`, `CODEX_API_KEY`, ordinary `OPENAI_BASE_URL` and Codex home. [Billing check](../scripts/lib/spend.sh#L368) |
| Native Claude | `ANTHROPIC_API_KEY`, `ANTHROPIC_AUTH_TOKEN`, `CLAUDE_CODE_OAUTH_TOKEN` and ordinary `ANTHROPIC_BASE_URL`. Bedrock, Vertex and Foundry switches enable their [corresponding login variables](../scripts/lib/keycard.py#L56). [Route checks](../scripts/lib/spend.sh#L351) |
| OpenRouter | Codex uses [OPENROUTER_API_KEY](../scripts/outsourcerer.sh#L14034). Claude gets the [translated ANTHROPIC_AUTH_TOKEN](../scripts/outsourcerer.sh#L13480). The standalone [Claude helper](../scripts/run-or-model.sh#L42) retains both names for the same key. |
| Claudex and local servers | [Claudex](../scripts/outsourcerer.sh#L12681) and the [local Claude bridge](../scripts/outsourcerer.sh#L13751) get a translated token. Local Codex uses [OSRC_LOCAL_KEY](../scripts/outsourcerer.sh#L13701). The [shim](../scripts/outsourcerer.sh#L13728) uses `OSRC_SHIM_KEY`. Put passwords in the login setting, outside the base URL. |
| HTTP lanes | The launcher writes [private request headers](../scripts/outsourcerer.sh#L2706) for [TokenRouter](../scripts/outsourcerer.sh#L13801), [local text](../scripts/outsourcerer.sh#L13634), [OpenRouter images](../scripts/outsourcerer.sh#L13189), [Gemini images](../scripts/outsourcerer.sh#L13165) and [Grok Bot](../scripts/lib/remote.sh#L783). The client needs no provider key in its environment. |
| Antigravity and Devin | [Antigravity](../scripts/lib/agy-launch.sh#L295) uses its sign-in and explicitly unsets the two Google keys. [Devin](../scripts/lib/devin-mcp.sh#L294) keeps its login through the home overlay. `DEVIN_API_KEY` and `DEVIN_TOKEN` are allowed. |
| OpenCode | [Go sign-in](../scripts/lib/lane-opencode.sh#L68) or `OPENCODE_API_KEY` and `OPENCODE_GO_API_KEY`. A qualified [provider/model](../scripts/lib/lane-opencode.sh#L111) selects the provider's keys. |
| Droid, Cursor, Warp and Cline | [Factory and Cursor](lanes-and-models.md#L112) use `FACTORY_API_KEY` and `CURSOR_API_KEY`. [Warp and Cline](../scripts/lib/spend.sh#L439) retain their own sign-ins and allow `WARP_API_KEY` and `CLINE_API_KEY`. |
| Hermes and Pi | [The launcher cannot inspect the selected account](../scripts/lib/spend.sh#L453). Both keep their saved sign-ins and allow `HERMES_API_KEY` or `PI_API_KEY` respectively. For external provider keys use a [recognized provider prefix](../scripts/lib/keycard.py#L41) or grant the name explicitly. |
