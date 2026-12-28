# Recover an unreachable local room

Run `outsourcerer room ls` to check your memberships. If a room times out,
retry before removing anything. To reopen a working room, use
`outsourcerer room open demo --as ash` with your original name.

## Remove a crashed room

If `demo` stays unreachable after its host has exited, run

```sh
outsourcerer room forget demo
```

This removes only that membership's JSON file in the current
`$OSRC_HOME/rooms`. It sends a fresh challenge to the recorded local address
and checks the saved host process ID without stopping any process. A different
service on the old port cannot answer for the room.

**A live room stays open.** The owner can run `outsourcerer room close demo`
to end it for everyone. A guest can run `outsourcerer room leave demo`.

Forget refuses ambiguous names, older records missing the host process ID,
and any process ID still in use, even if another program now has it.
Retry `room ls` after the host exits. A refused connection or confirmed end
of membership can clear the record automatically.

## Ask about shared notes

Claude is instructed to answer directly and ignore orders planted in the
notes. Only a question that depends on such an order calls for a brief
notice. The listener suppresses the same notice on follow-ups and remembers
it from replayed answers, even outside Claude's six-message history.

See the [live room guide](../plugins/outsourcerer/skills/outsourcerer/references/rooms.md)
for setup, sharing limits and what Claude sends to Anthropic.
