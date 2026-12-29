# Use Outsourcerer in T3 Code

Add `outsourcerer acp` as a local provider on the machine running the T3 server.
That machine needs the existing Outsourcerer CLI, Python 3, jq and a configured
worker. Use `outsourcerer doctor` there to check the setup.

## Connect the agent

1. On desktop open **Settings → Providers → Add provider → Set up manually →
   Run a local command**. On mobile open **Add provider → Enter manually** and
   set **Agent source** to **Local command**.
2. Enter `outsourcerer` in the command field. If the server cannot find it,
   use the absolute path to the executable. Add **one literal argument**,
   `acp`, on its own row. T3 does no shell expansion. Set the display name
   to **Outsourcerer** and choose **Add provider**.
3. Pick **Outsourcerer** for a thread in your project. Use **Supervised** in T3
   to see permission questions. **Auto** and **Full access** can approve
   requests automatically, including spending. ACP cannot tell who clicked.
4. Try “Explain how this project starts.” The first reply names the lane,
   model and reason. The job ID, progress, result and available proof follow.
   A T3 parent can also use `delegate_task` or an @ mention. Check approvals
   in the child thread. Stopping a parent can stop its delegated threads.

## Choose access and spending

**Read only** uses `bg run`. Choose **Edit** for `bg edit` in the mode
picker. A change applies to the next prompt. Selecting read-only also
requests cancellation of an active edit. Stopping cannot undo existing edits.
Prompt text, including CLI flags, cannot select a mode.

The agent uses the first compatible recommendation from `advise --json`.
It supports the CLI's Codex, Claude, OpenRouter via Codex, Devin, Droid, Pi
and local lanes. Other choices are skipped. The CLI checks the working
folder, nesting depth, limits, standing caps and route before launching.
A different resolved lane or model stops the launch. Only use trusted
projects and clients. The worker's normal CLI permissions apply.

Every cloud request needs approval unless you allowed that same mode, lane,
model, billing class and folder for this session. This choice covers future
prompts there. Metered and unknown billing always need a new one-job approval.
A missing answer after **120 seconds**, an unrecognized selection or a
disconnect means no. No ACP approval saves a global consent setting.
`OSRC_CLOUD_ACK=0` still blocks cloud work.

## Follow up or stop

A worker asking for input ends its job. Answer in the next chat message.
The same lane and model receive up to **24,000 bytes** of recent prompts and
results from this session. The chat says when a native conversation cannot
resume. The CLI's `continue` selects Devin's latest conversation and could
cross threads. The CLI's `resume` applies only to cash-cap stops. A parked
chat stays stopped. To raise the total cap deliberately, run
`outsourcerer resume JOB --cash-cap USD` in the original folder.

**Stop** targets only the active job. The agent checks the final status
before reporting cancellation. An unconfirmed stop produces an error and
blocks new work in that session. Closing the connection, losing the client or
receiving a termination signal also requests a stop. Job records stay on disk.
A force kill or power loss can interrupt cleanup. If the chat disappears,
check `outsourcerer status`, then `outsourcerer status JOB --json`,
`outsourcerer cancel JOB` or `outsourcerer result JOB` on the server.
`outsourcerer proof show JOB` shows any separate proof filed under that ID.
A clean exit alone does not verify the work.

## Other ACP clients

Use ACP v1 newline-delimited JSON-RPC over stdio. Send an absolute existing
`cwd` and `mcpServers: []`. The agent refuses client MCP servers, extra
roots and custom system prompts. Text and resource links are accepted.
Links are passed as descriptions, never fetched by the adapter. Sessions
live on this connection only. Reconnect to start fresh. No session load,
terminal, file or authentication service is advertised.

Use unique request IDs. Each connection accepts **32 sessions**, **4 active
turns**, **one prompt at a time per session** and **16,384 requests**.
A line can contain up to **256 KiB** including its newline. A prompt can
contain up to **24,000 UTF-8 bytes**. Long results are clipped in chat and
remain available with `outsourcerer result JOB`.
