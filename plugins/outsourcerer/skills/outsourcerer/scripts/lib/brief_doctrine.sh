# shellcheck shell=bash
# lib/brief_doctrine.sh -- the honesty doctrine every dispatched worker reads. _task_brief (factory-tasks.sh)
# prints it into tasks/<tid>/brief.md right after "Done when". The honesty guard (lib/guards/honesty.py)
# checks the lane's diff for exactly these moves, so the brief names the way to answer a finding.
_task_brief_doctrine() {
  printf '## Real work, no ceremony\n\n'
  printf -- '- If a test fails, fix the code, not the test. Never weaken, delete, skip or loosen a test, assertion, tolerance, timeout, golden file or check command to get green. If a test is genuinely wrong, leave it red and say why.\n'
  printf -- '- No gate bypasses: no `--no-verify`, no `|| true` on a check, no env flag that skips a guard, no stub or hand-written fixture standing in for the thing you claim to have proven.\n'
  printf -- '- Report what ran, as it ran: a red check is never rc=0. List what you did NOT run or verify. A truthful "no" beats an invented finding.\n'
  printf -- '- The honesty guard reads your diff. When it flags a change you believe is right, answer it in a commit body: `HONESTY <ID> <file>: <reason>`.\n\n'
}
