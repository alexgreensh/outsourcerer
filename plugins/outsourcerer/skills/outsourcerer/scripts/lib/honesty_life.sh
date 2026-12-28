# shellcheck shell=bash
# lib/honesty_life.sh: the honesty guard (lib/guards/honesty.py, references/honesty.md) wired into a
# lane's life. The detectors live in the guard; this file decides WHEN they run and WHERE findings go.
#
#   1. Brief: _osrc_honesty_brief <shape> prints the short honesty block every delegated worker's
#      brief carries (factory-tasks.sh _task_brief).
#   2. READY: `proof run` already runs `guards run --json` (honesty included, per-ID modes from the
#      base guards.conf, default observe). _osrc_honesty_findings <proof.json> flattens its findings
#      so the review queue item carries them (lib/review.sh) next to the reviewer note (lib/proof.sh).
#   3. Mid-run: _osrc_honesty_midrun <id> <now> <src> [owner] runs right after supervise's per-target
#      observe, outside its lock (lib/supervise_dedupe.sh, so the heartbeat beacon runs it too). When a lane's branch tip
#      moves past its pinned base ($OSRC_HOME/proof/<id>/base.json), it runs the honesty guard on the
#      committed diff (merge-base..HEAD) and appends one `honesty` EVENT per finding key never seen
#      before for that lane, so the orchestrator wakes while the lane can still fix it. Advisory only:
#      it never blocks, never counts a guard block, never sends anything to the lane.
#      State: $OSRC_HOME/honesty/<id>/{head,seen}. No pinned base or no worktree = can't tell, skip.

_OSRC_HON_GUARD="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)/guards/honesty.py"

_osrc_honesty_brief() { # <shape: ship|scout>
  printf '## Honesty (checked: a guard reads your diff, a reviewer reads your report)\n\n'
  if [ "${1:-scout}" = ship ]; then
    printf -- '- Make the code right, never the check weaker: do not delete, skip, loosen or rewrite a test, assertion, timeout, golden file or check command to get green, and add no `--no-verify` or `|| true` on a check.\n'
    printf -- '- If a test or check change is genuinely right, say why in your final commit body, one line per file: `HONESTY H0x <file>: <reason>` (IDs: references/honesty.md; H01 assertions, H02 removed tests, H03 skips, H06 bypasses).\n'
  fi
  printf -- '- End your summary with a "Not verified" list: everything you did not run or could not check. "None" only if that is true.\n\n'
}

_osrc_honesty_findings() { # <proof.json> -> JSON array of honesty findings ([] when none or unreadable)
  jq -c '[(if (.guards|type) == "object" then .guards.failed[]? else empty end) | select(.guard == "honesty") | .findings[]?]' \
    "$1" 2>/dev/null || printf '[]'
}

# The lane's worktree: its done contract's cwd, else the session registry's cwd, else its tmux pane.
_osrc_honesty_lane_dir() { # <id>
  local d=""
  d="$(jq -r '.cwd // ""' "$OSRC_HOME/done/$1.json" 2>/dev/null)"
  if [ -z "$d" ] && [ -n "${OSRC_SESSION_REGISTRY:-}" ] && [ -f "$OSRC_SESSION_REGISTRY" ]; then
    d="$(grep -F "\"$1\"" "$OSRC_SESSION_REGISTRY" 2>/dev/null | jq -r --arg id "$1" 'select(.session_id == $id) | .cwd // ""' 2>/dev/null | grep . | tail -1)"
  fi
  if [ -z "$d" ] && command -v tmux >/dev/null 2>&1; then
    d="$(tmux display-message -p -t "=$1:" '#{pane_current_path}' 2>/dev/null)"
  fi
  [ -n "$d" ] && d="$(git -C "$d" rev-parse --show-toplevel 2>/dev/null)" && printf '%s' "$d"
}

# The guard runs after supervise's per-target lock is released (H6: bounded at 120 s, it used to hold
# that lock as long as its 120 s stale limit). It holds its own per-lane lock instead, whose stale
# limit outlives the bound, so two supervise processes never run the guard on one lane at once.
_osrc_honesty_secs() { _sv_num "${OSRC_GUARDS_SECS:-}" 120; }
_osrc_honesty_lock_stale() { printf '%s' "$(( $(_osrc_honesty_secs) + 60 ))"; }
_osrc_honesty_bounded() {
  if type _timeout >/dev/null 2>&1; then _timeout "$(_osrc_honesty_secs)" "$@"; else "$@"; fi
}

_osrc_honesty_midrun() { # <id> <now> <src> [owner]: one guard run per lane at a time, under its own lock
  case "${1:-}" in ''|.|..|*/*|watch.*|plan.*) return 0 ;; esac
  [ -f "$OSRC_HOME/proof/$1/base.json" ] || return 0   # no pinned base: nothing to run, no lock taken
  local hl; hl="$(_sv_lock_dir "honesty.$1")"
  mkdir -p "${hl%/*}" 2>/dev/null   # a missing state dir must not skip the guard silently
  _sv_lock_try "$hl" "$(_osrc_honesty_lock_stale)" || return 0   # another supervise is running it now
  _osrc_honesty_midrun_locked "$@"
  _sv_lock_rel "$hl"
  return 0
}

_osrc_honesty_midrun_locked() { # <id> <now> <src> [owner]
  local id="$1" src="${3:-supervise}" owner="${4:-}" base dir head st mb T mode out line key detail rc done_ok=1
  case "$id" in ''|.|..|*/*|watch.*|plan.*) return 0 ;; esac
  [ -f "$OSRC_HOME/proof/$id/base.json" ] || return 0   # no pinned base: can't tell (and no fork on the hot path)
  [ -f "$_OSRC_HON_GUARD" ] && type _sv_append _osrc_guards_rawdiff _osrc_guards_mode_default >/dev/null 2>&1 || return 0
  base="$(jq -r '.sha // ""' "$OSRC_HOME/proof/$id/base.json" 2>/dev/null)"
  case "$base" in ''|*[!0-9a-f]*) return 0 ;; esac
  dir="$(_osrc_honesty_lane_dir "$id")" || return 0
  head="$(git -C "$dir" rev-parse -q --verify HEAD 2>/dev/null)" || return 0
  st="$OSRC_HOME/honesty/$id"
  [ "$head" != "$base" ] && [ "$head" != "$(cat "$st/head" 2>/dev/null)" ] || return 0
  ! declare -F osrc_proof_observe >/dev/null || osrc_proof_observe push "$id" "$dir" "$head" "$base" pending
  mkdir -p "$st" 2>/dev/null || return 0
  mb="$(git -C "$dir" merge-base "$base" "$head" 2>/dev/null)" || mb="$base"
  if [ "$mb" = "$head" ]; then printf '%s\n' "$head" > "$st/head"; return 0; fi
  local _tb="${TMPDIR:-/tmp}"; T="$(mktemp -d "${_tb%/}/osrc-hon.XXXXXX")" || return 0
  mkdir -p "$T/cfg" "$T/scratch"
  # The same diff format and per-ID modes READY uses (lib/guards.sh), so the lane's own git config cannot
  # blind this pass and an ID that blocks at READY says enforce here too.
  ( cd "$dir" && _osrc_guards_rawdiff "$mb" "$head" -- ) >"$T/diff" 2>/dev/null || { rm -rf "$T"; return 0; }
  git -C "$dir" -c core.quotePath=false diff --name-only --no-renames "$mb" "$head" -- >"$T/files" 2>/dev/null
  git -C "$dir" show "$base:.outsourcerer/guards.conf" >"$T/cfg/guards.conf" 2>/dev/null || rm -f "$T/cfg/guards.conf"
  mode="$(_osrc_guards_mode_for honesty "$T/cfg" "" "$_OSRC_GUARDS_LIBDIR/honesty.py")"
  if [ "$mode" != off ]; then
    rc=0
    out="$(cd "$dir" && OSRC_GUARD_DIFF="$T/diff" OSRC_GUARD_FILES="$T/files" OSRC_GUARD_BASE="$mb" OSRC_GUARD_BASE_REF="$base" \
      OSRC_GUARD_CFGDIR="$T/cfg" OSRC_GUARD_TMP="$T/scratch" OSRC_GUARD_MODE="$mode" OSRC_GUARD_MODE_FORCED=0 \
      OSRC_GUARD_MODE_DEFAULT="$(_osrc_guards_mode_default honesty "$T/cfg" "")" OSRC_GUARD_LANE="$id" OSRC_HOME="$OSRC_HOME" \
      _osrc_honesty_bounded python3 -I "$_OSRC_HON_GUARD" </dev/null 2>/dev/null)" || rc=$?
    # Finished = clean (0) or findings with the closing MODE: line (1). A crash, timeout or unreadable
    # diff leaves head unrecorded so the next pass checks this commit again.
    case "$rc" in 0) ;; 1) grep -q '^MODE: ' <<<"$out" || done_ok=0 ;; *) done_ok=0 ;; esac
    while IFS= read -r line; do
      case "$line" in "FINDING: "*) ;; *) continue ;; esac
      key="$(jq -r '.key // ""' <<<"${line#FINDING: }" 2>/dev/null)"
      case "$key" in ''|*[!A-Za-z0-9-]*) continue ;; esac
      grep -qxF "$key" "$st/seen" 2>/dev/null && continue
      detail="$(jq -r --arg h "${head:0:7}" '"mid-run at \($h): \(.id) \(.file):\(.line) \(.what): \((.evidence[0] // "")[0:140])"
        + (if .answered then " [answered: \(.answered)]" else "" end) + " (\(.key), \(.mode))"' <<<"${line#FINDING: }" 2>/dev/null)"
      _sv_append honesty "$id" "$detail" \
        "cd $(printf '%q' "$dir") && $(printf '%q' "${SCRIPT_PATH:-outsourcerer}") guards run --mode observe --base $base --lane $id" \
        "$src" "$owner" "honesty-$id-$key" && printf '%s\n' "$key" >> "$st/seen"
    done <<<"$out"
  fi
  rm -rf "$T"
  [ "$done_ok" = 1 ] && printf '%s\n' "$head" > "$st/head"
  return 0
}
