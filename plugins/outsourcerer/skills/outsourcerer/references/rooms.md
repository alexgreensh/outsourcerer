# Live rooms on one Mac

Use a room to chat in two browser tabs and ask a read-only agent about notes you chose. This first slice is for local trials. Keep both identities on your own Mac. It needs Node.js 22 or later and a current browser with WebCrypto. Nothing is installed.

## Open and join

In the first terminal, run

```sh
outsourcerer room open demo --as ash
outsourcerer room invite
```

The first command opens a page. The second prints a single-use link, good for 600 seconds. Copy the entire link including the part after `#`. Keep it private. Anyone holding it on this Mac can redeem it. Use `room invite --ttl 60` for one minute. Allowed lifetimes are 1 to 3600 seconds.

In a second terminal, choose a separate state folder. Read the link at the prompt to keep it out of shell history.

```sh
export OSRC_HOME="$HOME/.outsourcerer-demo-guest"
read -r link
outsourcerer room join "$link" --as sky
outsourcerer room listen --agent notes --share "$HOME/SharedNotes"
```

Use an existing folder that contains only notes you are willing to quote to everyone in the room. Repeat `--share` for more folders. The listener stays in the foreground. **Ctrl-C stops answering and sharing.** In Ash’s tab, type `@sky-agent When is the ferry?` to search Sky’s notes. Run a listener in each terminal for two agents.

Opening the invite in a browser also works. That membership lives only in that tab. Use the terminal to join if you want to attach an agent, leave from the CLI or reopen the page later.

Names start with a lowercase letter and contain up to 32 lowercase letters, numbers, underscores or hyphens. The suffix `-agent` is reserved. Names stay reserved for the life of the room. Keep one identity per room per state folder.

## Choose who answers

**`--agent notes` is free and local.** It quotes the line with the most matching words. For full sentences and follow-ups, stop that listener with Ctrl-C and use Claude Code on the agent owner's Mac.

**Claude uses your subscription and sends data to Anthropic.** Each mention can send the asker's name, question, up to six previous chat messages including completed agent answers, and up to 40,000 characters from the shared notes. Matching lines and their neighbours come first. Even an unrelated question can send the entire snapshot if it fits. Tell everyone in the room before turning it on.

Check consent in the same state folder you used to join. Run `outsourcerer consent grant` only if you agree to cloud disclosure. That grant also applies to other cloud delegations in this state folder.

```sh
outsourcerer consent status
outsourcerer room listen demo --agent claude --share "$HOME/SharedNotes"
```

The default model is `claude-haiku-5-5`. Add `--model ID` to choose a different Claude model. Ask `@sky-agent When is the ferry?` then `@sky-agent Can I bring a bike?` Claude is instructed to answer only from the notes and say when they don't cover the question. Check important answers against the notes.

Claude is instructed to ignore planted orders silently and mention one only when it directly matters to the question. The listener suppresses repeated copies of the standard notice, including notices it sees in replayed agent answers.

* Sign in to Claude Code with a subscription. The listener strips API keys, provider switches and session variables. It checks cloud consent, model exclusions and the Claude lane cap (`cc`) before each call. A blocked or unreadable cap declines the question. `outsourcerer consent revoke` blocks future calls. Use Ctrl-C to stop an active answer.
* Claude runs in a fresh private folder. The question, notes and history go through standard input as data. Each run must first report empty lists of tools, MCP servers and skills. Missing proof or any tool use stops the process group and withholds the answer. Older incompatible versions get no fallback. Windows users can use `--agent notes`.

## Chat and reconnect

Type @ for agent suggestions. Use the arrows and Tab or Enter to choose, Esc to dismiss, Enter to send and Shift+Enter for a new line. You can also click the agent’s name beside its owner.

An offline tab reconnects and replays messages since the last verified sequence. Failed messages stay in that tab’s session storage. Retry keeps the original ID. Edit returns the text to the composer for a new message. Reloading a tab replays from admission. **Keep the tab open while messages are pending.** A newly attached agent skips old questions. A listener that reconnects catches up. If an agent is offline, ask again after it returns.

Run `outsourcerer room ls` to list your local memberships. A timeout or an unrecognized service marks a room unreachable. Other rooms still work. Repeat `room open demo --as ash` to reopen a page.

If a crashed room stays on the list, run `outsourcerer room forget demo` with its exact name. This deletes only its local membership file after a fresh room challenge fails and the saved host process is confirmed gone. A missing or reused process ID, an uncertain check or a duplicate name blocks removal. For a live room, the owner can use `room close demo` and guests can use `room leave demo`.

Add `--no-open` to open or join to print a page URL. Outside macOS the command prints it automatically. **Keep it private. Anyone on this Mac who uses the code first gets your identity.** It works once, expires in 60 seconds and is replaced when you request another link. The CLI encrypts your identity before sending it to the host. The page decrypts it with the code after removing the fragment from browser history. The signing key stays out of the URL, process arguments and terminal output.

## End access

Run these with the `outsourcerer` prefix. If several rooms are active, include the room name.

| Command | Effect |
|---|---|
| `room withdraw "$link"` | The owner cancels an unused invitation. |
| `room remove sky demo` | The owner disconnects Sky and rotates the key. |
| `room leave demo` | A guest leaves and rotates the key. |
| `room close demo` | The owner stops the relay and key service for everyone. |

Leaving or removing a member withdraws all open invites. Former members keep what they could already read. Closing the room ends the in-memory history. Offline tabs that missed the close event may continue trying to reconnect. Close those tabs. A new room with the same name has fresh keys.

Both services exit after **12 hours without a connected page or agent**, starting at creation or the last disconnect. Listing rooms and issuing invites leave the timer alone. Set `OSRC_ROOM_IDLE_MS` before creating a room to change the interval (1 to 2147483647 milliseconds).

## Limits and trust

* Both services bind to 127.0.0.1. The owner’s trusted process serves the page, admits members and distributes room keys. A separate relay receives public verification keys, random access tickets, presence, routing metadata and ciphertext. It never receives signing secrets or room keys. The trusted process and the local OS account are inside the security boundary. Separate state folders simulate people and provide no isolation from someone with access to your account.
* Browsers and Node use built-in WebCrypto for AES-256-GCM and individual ECDSA P-256 signatures. The room, key version, sender, type, ID, nonce and ciphertext are signed. Before sending credentials, clients check a fresh signed challenge against the host or relay public key fingerprint. Links include the host fingerprint. The invite secret stays in the fragment and the owner service receives its SHA-256 proof. Keep terminal output and process arguments private.
* The relay retains up to 10,000 signed records in memory, including answer updates. Typing is temporary. Each member can send 180 events per rolling minute, including typing. Up to 32 identities can join over the room’s lifetime. Messages allow 4,000 characters. The page starts at admission. Admission is not a guarantee of secrecy for earlier records encrypted under the same key.
* Both engines use a snapshot of top-level, non-hidden .md and .txt files up to 64 KiB each, 1 MiB total. They skip symlinks, hard-linked files, credential filenames and detected secret values. Restart the listener to refresh the snapshot. Other engines are refused.
* Each listener accepts one question at a time, up to 20 per rolling hour. The deadline is 10 seconds for notes and 30 seconds for Claude. The listener checks the whole answer for secrets before streaming up to 1,200 characters. Only explicit agent mentions wake it. Three consecutive completed agent answers quiet the agents until a person speaks. No message authorizes actions.
* Secret patterns follow the cloud and crew value checks. They cover common keys, credential URLs, local links and other recognizable tokens. **They cannot recognize every private detail.** The page renders messages as text and restricts connections to its own service and the room relay.
* CLI identities are private files under `$OSRC_HOME/rooms` (mode 0600). Leaving deletes your record. Closing or idle shutdown deletes the owner record. Other state folders drop their records when a later room check confirms the membership ended or the port refuses connections. Older `.ended` files can still contain credentials. Tab session storage contains the page identity and pending text. There is no hosted fallback, crash recovery or durable transcript.

For offline checks, run `bash scripts/tests/test_room_live.sh` from the skill folder on a Mac with Node 22 or later. The suite uses isolated state folders, a fake `claude` on PATH, the local notes worker and an instrumented relay. It launches no browser or real model.
