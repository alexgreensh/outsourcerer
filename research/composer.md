# Lane composer: D21, text typed into an open approval menu freezes the lane

## What the screen really shows (live capture, Claude Code 2.1.345, Haiku, throwaway pane)
- Open menu footer is now lower case: `tab to amend · ctrl+x r to report unwanted prompt · esc to cancel`.
  The Claude reader matched only `Esc to cancel`, so every 2.1.345 permission menu fell to the generic
  reader (`approval [other]`, no command): the approver could never auto-approve on that version. Fixed.
- Text typed while the menu is open: the menu's cursor row disappears, its footer becomes
  `Send or clear your message to answer · ctrl+s to stash`, and a composer box with the text is drawn
  under the menu. Pressing `1` appends "1" to the text (captured: `please also report the date1`).
- One `C-u` clears one composer row; a wrapped two-row draft needed two. After the clear the menu comes
  back with `❯ 1. Yes`.
- Worse than the brief said: pressing **Enter** with text under the menu sent nothing visible AND picked
  the highlighted row, i.e. approved the command. The old send path pressed Enter if the menu opened
  between typing and Enter (it only checked for a modal with no composer). Now it never does.

Fixtures (all real, paths scrubbed): `tests/fixtures/screen/cc-menu-v2345.ansi`, `cc-menu-composer-unsent.ansi`,
`cc-menu-composer-unsent-keyed.ansi`, `cc-menu-composer-unsent-wrapped.ansi`, `cc-menu-composer-partial-clear.ansi`,
`cc-menu-composer-cleared.ansi`.

## Fix
1. Screen state `menu-unsent` (lib/screen.sh): composer holds text AND the `Send or clear your message to
   answer` footer sits above it. The menu above is still parsed (kind, command). JSON face: waiting-approval.
   Consumers updated: supervise, fleet row, hub-perf, lane_life, owner_state, review, menu detect (`MENU blocked`).
2. `session send` / autonudge never type into a menu: refused with zero keys, `menu open, message queued`,
   message stored in `$OSRC_HOME/sendq/<sid>/`. A menu that opens mid-typing: Enter NOT pressed, our text
   cleared, message queued. Queued messages are delivered in order by the next `session send` and by
   supervise once the pane is idle/working/composer (lib/composer_menu.sh).
3. Every answer clears first: `session answer <sel>` and the approver run `_osrc_composer_unblock_locked`
   under the endpoint lock (C-u until the menu is back, up to 8; the text is queued unless it is only answer
   keys). Won't clear -> nothing answered, rc 1 with the reason. After the answer the existing close check
   runs; a menu that is still blocked is not "none", so rc 1, never silent success. `session answer` with no
   selector clears and then lists the options.
4. supervise: `EVENT composer-blocked <id> ... menu blocked by unsent composer text ("Send or clear your
   message to answer"): clear the composer, then answer ...` with `NEXT OUTSOURCERER_TMUX=<id> ... session
   answer   # clears the composer first ...`. Priority 1, 5-minute reminder, like approval.

## Proof
- `bash tests/test_composer_menu.sh` -> 24 passed, 0 failed (new, registered in conformance.sh).
- `bash tests/test_screen_state.sh` -> 294 passed, 0 failed (6 table rows added for the new fixtures).
- test_managed_send, test_approver_tick, test_approver_table, test_screen_alerts: 0 fails.
- test_session_send_verify: 4 fails, identical on the untouched base worktree (pre-existing: it greps outsourcerer.sh
  for refusal strings that moved to lib/send.sh in 0.18.2). Left red, not touched.
- test_stall: 4 fails (`session answer` killed by its own 30s alarm, rc 142) on BOTH my branch and the untouched base,
  run side by side at load average ~69: load timeouts, not this change.
- Live, real Claude pane (not committed, run by hand): typed text + "1" into an open menu ->
  `osrc_screen_state` = `menu-unsent`; `session send` refused with "menu open, message queued"; then
  `_managed_menu_answer <pane> 4` printed "cleared unsent composer text over the menu (1 x C-u)", rc 0, menu
  closed ("Interrupted · What should Claude do instead?"); `osrc_sendq_flush` delivered both queued messages
  into the composer, queue empty.

## Not verified
- Codex / Devin / agy / Gemini: no capture of text typed under their menus, so `menu-unsent` is Claude-only.
  Their existing guard (no composer + menu = refuse) is unchanged.
- The live test stubbed `_managed_endpoint_live` (no session registry for the throwaway pane); the rest was real.
- The queued composer text keeps any answer keys that were appended to a real message ("...date1"); text
  that is only keys ("1", "y") is dropped. Queue order is by queue time, not typing time.
- The full conformance run was not done (targeted suites only, per brief). test_supervise did not finish inside the
  time box under load 69 (it was still passing when cut off); its composer-blocked path is covered in test_composer_menu.

## Worksheet
- Gate: tests/test_screen_state.sh gained 6 TABLE rows for the new real fixtures (its own check demands every
  fixture be in the table); no assertion removed or loosened. tests/conformance.sh: registered the new suite.
  The refusal strings older tests grep for ("send refused: modal open", "interactive choice menu") are kept.
- Real work: one commit. Behaviour: menu-unsent state, send queues instead of typing, answers clear first and
  fail loudly, supervise composer-blocked event, 2.1.345 lower-case footer. Proof: the two suites above.
- Honesty: live run stubbed endpoint liveness only. Nothing else mocked beyond the tests' fake tmux replaying
  real captures. outsourcerer.sh: one line changed (no growth).
