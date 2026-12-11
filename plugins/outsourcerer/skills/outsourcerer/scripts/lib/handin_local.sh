# shellcheck shell=bash
# lib/handin_local.sh: supervise stops crying wolf, and never misses a local hand-in (2026-12-11, D11-D13).
# Sourced by outsourcerer.sh (lib loader); function definitions only.
#  1. A lane added with `lane add --repo <local clone>` that committed READY on its branch without
#     pushing read "never started: no push after 45m": the poll read only the remote. The poll now also
#     reads that clone's branch, and a local tip newer than the remote one is the lane's head.
#  2. A tmux lane whose worktree HEAD is a READY commit made in its latest working stretch has handed
#     in: supervise reports it done instead of autonudging it 5 minutes later.
#  3. Rows about a session its owner ended (`session stop`), and approval rows for a menu that is no
#     longer open, are not delivered: they describe something nobody can act on any more.
#  4. A lane idle while its own background shell runs is not stalled while that shell's processes
#     are burning CPU (a long test run): the stall clock restarts on real progress.

# ---- 1. the local clone of a remote lane ----------------------------------------------------------------
_osrc_lane_local_repo() { # <lane-json> -> the non-bare local clone the lane was added with; rc 1 when none
  local r; r="$(jq -r '.repo // ""' "$1" 2>/dev/null)"
  [ -n "$r" ] && [ -d "$r" ] || return 1
  [ "$(git -C "$r" rev-parse --is-bare-repository 2>/dev/null)" = false ] || return 1
  printf '%s' "$r"
}
# The local branch tip when it is the lane's newest work: the remote has no such branch, or the remote
# tip is an ancestor of the local one. A local branch behind or diverged from the remote is ignored.
_osrc_lane_local_tip() { # <lane-json> <branch> <remote-head-or-empty>
  local r l; r="$(_osrc_lane_local_repo "$1")" || return 1
  l="$(git -C "$r" rev-parse -q --verify "refs/heads/$2^{commit}" 2>/dev/null)" || return 1
  [ -n "$l" ] && [ "$l" != "$3" ] || return 1
  [ -z "$3" ] || git -C "$r" merge-base --is-ancestor "$3" "$l" 2>/dev/null || return 1
  printf '%s' "$l"
}

# ---- 2. a READY commit in the pane's worktree -----------------------------------------------------------
_sv_session_start() { # <id> -> epoch of the session's latest registry start; rc 1 when unknown
  local s
  s="$(_state_jsonl_read "$OSRC_SESSION_REGISTRY" 2>/dev/null | jq -rs --arg id "$1" \
    '[.[] | select(.session_id == $id and .event == "start") | (.ts // "" | fromdateiso8601? // empty)] | max // empty' 2>/dev/null)"
  case "$s" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s' "$s"
}
_sv_pane_cwd() { # <pane>
  local c; c="$(tmux display-message -p -t "$1" '#{pane_current_path}' 2>/dev/null)" || return 1
  [ -n "$c" ] && [ -d "$c" ] || return 1
  printf '%s' "$c"
}
# 0 + "READY commit <sha7> on <branch>: <subject>" when the pane's worktree HEAD subject carries the
# READY marker and was committed after the lane's latest working stretch began (else after its
# session started). A READY commit from an earlier round, with work since, is not a hand-in.
_sv_local_ready() { # <id>
  local cwd line sha ct subj floor br
  cwd="$(_sv_pane_cwd "$1")" || return 1
  line="$(git -C "$cwd" log -1 --format='%H %ct %s' 2>/dev/null)" || return 1
  read -r sha ct subj <<<"$line"
  case "$ct" in ''|*[!0-9]*) return 1 ;; esac
  _osrc_msg_ready "$subj" "${OSRC_READY_MARKER:-READY}" || return 1
  floor="$(_sv_stretch_start "$1")"
  if [ "$floor" -le 0 ] 2>/dev/null; then floor="$(_sv_session_start "$1")" || return 1; fi
  [ "$ct" -ge "$floor" ] || return 1
  br="$(git -C "$cwd" rev-parse --abbrev-ref HEAD 2>/dev/null)"
  _SV_LOCAL_READY_SHA="$sha"
  printf 'READY commit %s on %s: %s' "${sha:0:7}" "${br:-HEAD}" "$(printf '%s' "$subj" | cut -c1-100)"
}
_sv_local_ready_fp() { # <id> -> commit:<sha> of the hand-in commit, or nothing
  _sv_local_ready "$1" >/dev/null && printf 'commit:%s' "$_SV_LOCAL_READY_SHA"
}

# ---- 3. rows nobody can act on any more --------------------------------------------------------------------
# Ended on purpose: the registry's last event is `end` and not the beacon's crash-reap (same rule as
# _sv_observe_gone). A restarted session's last event is `start` again, so it is live.
_sv_target_stopped() { # <id>
  local last ev rc
  type _session_registry_last_event >/dev/null 2>&1 || return 1
  last="$(_session_registry_last_event "$1" 2>/dev/null)"; [ -n "$last" ] || return 1
  ev="$(printf '%s' "$last" | jq -r '.event // empty' 2>/dev/null)"
  rc="$(printf '%s' "$last" | jq -r '.receipt // empty' 2>/dev/null)"
  [ "$ev" = end ] && [ "$rc" != crash-reap ]
}
# A live tmux pane that is not showing an approval prompt now: its approval was answered. A menu
# still open under unsent composer text (menu-unsent) is NOT answered: its rows stay live.
_sv_approval_closed() { # <id>
  local cap
  have tmux || return 1
  tmux has-session -t "=$1" 2>/dev/null || return 1
  cap="$(_osrc_screen_capture "$1" 2>/dev/null)" || return 1
  _osrc_screen_analyze_text "$(_osrc_screen_engine_of "$1" 2>/dev/null)" <<<"$cap"
  case "${OSRC_SCR_STATE:-}" in approval|menu-unsent) return 1 ;; esac
}
# Filter delivery rows (TSV: prio ts kind target detail next id). A hand-in (done, unreviewed) and
# informational rows always pass; one verdict per target per call.
_sv_rows_live() { # <rows>
  local tab row kind tgt seen_stop="" seen_live="" seen_closed="" seen_open=""
  tab="$(printf '\t')"
  [ -n "$1" ] || return 0
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    IFS="$tab" read -r _ _ kind tgt _ <<<"$row"
    case "$kind" in done|unreviewed|approved|nudged|drift|watcher-lost|card) printf '%s\n' "$row"; continue ;; esac
    case "$tgt" in supervise|card|all|''|-) printf '%s\n' "$row"; continue ;; esac
    case " $seen_stop " in *" $tgt "*) continue ;; esac
    case " $seen_live " in *" $tgt "*) ;; *)
      if _sv_target_stopped "$tgt"; then seen_stop="$seen_stop $tgt"; continue; fi
      seen_live="$seen_live $tgt" ;;
    esac
    case "$kind" in approval|approval-not-landed)
      case " $seen_closed " in *" $tgt "*) continue ;; esac
      case " $seen_open " in *" $tgt "*) ;; *)
        if _sv_approval_closed "$tgt"; then seen_closed="$seen_closed $tgt"; continue; fi
        seen_open="$seen_open $tgt" ;;
      esac ;;
    esac
    printf '%s\n' "$row"
  done <<<"$1"
}

# ---- 4. is the background shell making progress ------------------------------------------------------------
# CPU (centiseconds) used by the pane's background shells: every shell process below the pane whose
# parent is a non-shell (the engine spawned it), plus all of its descendants. The pane's own login
# shell (no parent below the pane) and the engine's other children (MCP servers) do not count.
_sv_tree_cpu() { # <pane-pid>
  ps -axo pid=,ppid=,time=,comm= 2>/dev/null | awk -v r="$1" '
    function cs(x,  a, m, k, i, d, s) { d = 0; if (index(x, "-")) { split(x, a, "-"); d = a[1]; x = a[2] }
      k = split(x, m, ":"); s = 0; for (i = 1; i <= k; i++) s = s * 60 + m[i]; return int((d * 86400 + s) * 100) }
    function shell(c,  b) { b = c; gsub(/[()]/, "", b); sub(/^.*\//, "", b); sub(/^-/, "", b); return b ~ /^(bash|zsh|sh|dash|ksh|fish)$/ }
    { n++; p[n] = $1; pp[n] = $2; t[n] = $3; c = $4; for (i = 5; i <= NF; i++) c = c " " $i; sh[$1] = shell(c); par[$1] = $2 }
    END {
      inn[r] = 1; ch = 1
      while (ch) { ch = 0; for (i = 1; i <= n; i++) if (!(p[i] in inn) && (pp[i] in inn)) { inn[p[i]] = 1; ch = 1 } }
      for (i = 1; i <= n; i++) if (p[i] != r && (p[i] in inn) && sh[p[i]] && !sh[pp[i]] && (pp[i] in inn)) bg[p[i]] = 1
      ch = 1; while (ch) { ch = 0; for (i = 1; i <= n; i++) if (!(p[i] in bg) && (pp[i] in bg)) { bg[p[i]] = 1; ch = 1 } }
      s = 0; for (i = 1; i <= n; i++) if (p[i] in bg) s += cs(t[i]); printf "%d\n", s }'
}
# state/<id>.bgcpu = "<ts> <cs>": the reading progress is measured from. rc 0 = the shells used at least
# OSRC_BG_CPU_MIN_CS (default 200, two CPU-seconds) since it (baseline moves to now); rc 2 = first
# reading (no verdict yet); rc 1 = no progress, or the pane's processes cannot be read.
_sv_bg_progress() { # <id> <now>
  local f pid cur ts=0 base=0 min
  f="$(_sv_lanes)/state/$1.bgcpu"; min="$(_sv_num "${OSRC_BG_CPU_MIN_CS:-}" 200)"
  pid="$(tmux display-message -p -t "$1" '#{pane_pid}' 2>/dev/null)"
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  cur="$(_sv_tree_cpu "$pid")"; case "$cur" in ''|*[!0-9]*) return 1 ;; esac
  mkdir -p "${f%/*}" 2>/dev/null
  if ! read -r ts base 2>/dev/null < "$f"; then printf '%s %s\n' "$2" "$cur" > "$f"; return 2; fi
  base="$(_sv_num "$base" 0)"; ts="$(_sv_num "$ts" 0)"
  # shells changed (CPU went down), or a reading from an earlier idle episode: start a new baseline
  if [ "$cur" -lt "$base" ] || [ $(( $2 - ts )) -gt $(( 2 * $(_sv_stall_secs) )) ]; then printf '%s %s\n' "$2" "$cur" > "$f"; return 2; fi
  [ $(( cur - base )) -ge "$min" ] || return 1
  printf '%s %s\n' "$2" "$cur" > "$f"
  return 0
}
