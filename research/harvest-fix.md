# harvest-fix: torture H12 (Devin overlay harvest data loss)

## Finding
H12, real. `_dv_overlay_harvest` (lib/devin-mcp.sh) did `mv -f` of every plain file a job left in its lean HOME
over the real HOME and simply deleted every shadowed MCP-source file. Three data-loss paths:
1. A job tool that writes by tmp+rename (git, npm, editors) turned `~/.gitconfig -> dotfiles/gitconfig` into a plain file.
2. A file the user edited while the job ran was overwritten by the job's copy.
3. Devin's own `~/.config/devin/config.json` writes (token refresh) were deleted with the shadow copy.

## Fix (lib/devin-mcp.sh)
- The job's start time is the overlay's `<home>.pid` mtime (written before populate). `find -H <path> -newer`
  (nanosecond mtime on APFS) tells whether the user changed a real path, or a symlink's target, during the job.
- A plain file goes back only onto a path nobody changed since the start. A real symlink is written through
  (`cat > link`), never replaced.
- Build writes `<home>.manifest` (cksum of each stripped config as built). A stripped config with the same cksum
  is dropped (so a user's concurrent edit of it stands). A changed one is merged: job's JSON with the real file's
  `mcpServers`/`mcp`/`projects.*.mcpServers` restored, then written back (through a symlink if there is one).
- Every conflict (user changed it, real path is a dir or a dangling link, merge or move failed) moves the job's
  version to `$OSRC_HOME/dv-jobs/kept/<home>/<relpath>` with a WARN naming both paths. Nothing is dropped, and the overlay is still removed.
- Our generated `.config/devin/mcp_config.json` is still discarded (it is the lean list, not the user's).

## Test: tests/test_devin_harvest.sh (new, registered in conformance.sh next to test_devin_mcp_reap)
Covers the symlinked dotfile rewritten by tmp+rename, a concurrent user edit to a plain file, a concurrent user
edit through a symlink, an untouched file taking the job's rewrite, a Devin config.json token refresh with
MCP servers kept, a stripped config the job left alone while the user edited it, a new file the job created,
overlay removal, and a config.json both sides changed.

Red on the parent commit 6d46bc8 code: `7 passed, 7 failed` (symlink replaced, job edit not in target,
.npmrc clobbered, job version unreported, zshrc-through-link clobbered, config.json token dropped, conflict unreported).
Green after the fix: `14 passed, 0 failed` under bash 5 and /bin/bash 3.2.
The torture repro (data-integrity r1/t.sh, re-pointed at this tree) now shows `.gitconfig` still a symlink with
`[jobedit]` in its target, `.npmrc` = user's edit with the job's copy parked under kept/, and devin config `{"token":"T2-refreshed","mcpServers":{"x":{}}}`.

## Suites run
- tests/test_devin_harvest.sh: 14/0 (bash) and 14/0 (/bin/bash 3.2)
- tests/test_devin_mcp_reap.sh: 20/0 (owns the overlay build/cleanup/sweep)
- tests/test_delegate_attribution.sh: rc 0 (the other file that mentions harvest)
- scripts/check_file_size.py: OK (devin-mcp.sh 283 lines)

## Open / notes
- A merged config.json is re-serialised by jq (pretty-printed, key order: job's keys then MCP tables). Content is kept, formatting is not.
- MCP servers a job itself added to a stripped config are dropped at merge (the real file's tables win). That matches the lean policy, but it is a choice.
- `dv-jobs/kept/` is never pruned. It only grows on a conflict, which is rare, and deleting the user's data on a timer felt wrong.
- Same-second edits rely on the filesystem's sub-second mtime (APFS, ext4: yes; HFS+: 1 s, where an edit in the job's first second would look unchanged).

## Not verified
- No real `devin` run (stub/direct harness only). Whether real Devin refreshes tokens in config.json versus another file is the torture row's guess; either way, the change keeps the write.
- Full conformance.sh not run (targeted suites only, per the brief). Linux not run.

## Worksheet
- Gate: added one suite name to conformance.sh `_ALL_SUITES` plus a comment line. No existing test, check or golden changed.
- Real work: one commit; harvest no longer replaces symlinks, clobbers concurrent edits or drops Devin config writes.
  Proof: `bash plugins/outsourcerer/skills/outsourcerer/scripts/tests/test_devin_harvest.sh`.
- Honesty: nothing mocked beyond the job itself, which is simulated by direct file writes on a real overlay built by the real `_dv_lean_home_build`. Nothing claimed that was not run.
