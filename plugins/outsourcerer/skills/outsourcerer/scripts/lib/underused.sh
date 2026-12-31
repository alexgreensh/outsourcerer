# underused.sh: serial orchestration is the bug. Two checks catch it where it starts:
#   1. At launch (every bg / auto-detach path, and session start/send): a single lane whose brief lists
#      several independent deliverables gets one line saying how to split it, with the exact
#      `plan start` command, and a ready tasks file at $OSRC_HOME/splits/<id>.tasks.
#   2. Live (supervise, per orchestrator): `EVENT underused` when ready, independent work waits while
#      fewer lanes run than the derived launch cap allows (lib/fanout.sh): unlaunched tasks of the
#      orchestrator's current plan with no unmet after=, or a running lane that has a split file.
#      NEXT is the exact launch command. Rate-capped (OSRC_SUPERVISE_UNDERUSED_SECS, 120s between
#      checks) and deduped (the same ready set is repeated only after OSRC_SUPERVISE_UNDERUSED_REMIND,
#      1800s). A resource gate that says "not now" (load, disk, swap) is not underuse: no event.
#      Neither is a plan its owner paused (`plan auto off`): the nudge would relaunch what they stopped.
# Sourced by outsourcerer.sh's lib/*.sh glob; only CALLS other functions at run time. bash 3.2 safe.

# _osrc_fo_items <brief> -> one top-level list item per line ("1. x", "2) x", "- x", "* x" at column 0),
# prefixed "dep<TAB>" when the item reads as depending on the one before (then/after/once/finally/
# using the/from step), else "ind<TAB>". Nested (indented) items are part of their parent. Items that
# describe the job are left out: those under a heading such as Rules, Proof, Files or Context (a # line,
# or a line that ends with a colon), those in a code block, and those that only forbid something.
_osrc_fo_items() {
  printf '%s\n' "$1" | awk '
    /^(```|~~~)/ { code = !code; next }
    code { next }
    /^#+[ \t]/ || /^[^-*0-9 \t].*:[*_]*[ \t]*$/ || /^\*\*.*:?\*\*:?[ \t]*$/ {
      h = tolower($0); gsub(/^[#*_ \t]+|[:*_ \t]+$/, "", h)
      about = (h ~ /^((ground|house|hard|the) )?(rules?|constraints?|limits?|guardrails?|proofs?|tests?|testing|checks?|verif[a-z]*|acceptance|done( when)?|definition of done|files?|scope|out of scope|non-goals?|context|background|prior art|notes?|evidence|examples?|references?|output|report|format|do not|never)([^a-z]|$)/)
      next
    }
    about { next }
    /^([0-9]+[.)]|[-*])[ \t]+[^ \t]/ {
      t = $0; sub(/^([0-9]+[.)]|[-*])[ \t]+/, "", t); gsub(/\|/, "/", t); gsub(/\t/, " ", t)
      l = tolower(t); if (l ~ /^(do not|don.t|never|avoid) /) next
      path = t; sub(/[ \r]+$/, "", path)
      if (path ~ /^`[^`]*`$/ || path ~ /^"[^"]*"$/) {
        path = substr(path, 2, length(path)-2); gsub(/ /, "_", path)
      }
      gsub(/\\/, "/", path)
      if (path !~ /[[:space:]]/ && (path ~ /\// || path ~ /\.[[:alnum:]_-]+(:[0-9]+)?$/ ||
          path ~ /^(README|Makefile|Dockerfile|LICENSE)$/)) next
      dep = (l ~ /^(then|after|once|finally|next)[ ,]/ || l ~ /(using the (result|output)|from step|the above|previous step)/)
      printf "%s\t%s\n", (dep && n > 0 ? "dep" : "ind"), substr(t, 1, 300); n++
    }'
}

# _osrc_fo_brief_text <args...> -> the brief among launch args: the longest argument; when that is a
# readable file (a brief passed by path, or @path), its contents.
_osrc_fo_brief_text() {
  local a best=""
  for a in "$@"; do [ "${#a}" -le "${#best}" ] || best="$a"; done
  case "$best" in @*) [ -f "${best#@}" ] && best="${best#@}" ;; esac
  if [ "${#best}" -lt 1024 ] && [ -f "$best" ] && [ -r "$best" ]; then head -c 200000 "$best" 2>/dev/null; else printf '%s' "$best"; fi
}

_osrc_fo_split_path() { printf '%s/splits/%s.tasks' "$OSRC_HOME" "$1"; }

# _osrc_fo_split_file <id> <brief> -> writes $(_osrc_fo_split_path id) and prints "<independent> <total>"
# when the brief holds at least OSRC_FANOUT_SPLIT_MIN (3) independent deliverables; rc1 otherwise.
_osrc_fo_split_file() {
  local id="$1" items ind tot f min
  # A brief that asks for one verdict is one review: its numbered questions and context notes are not separate jobs.
  case "$2" in *VERDICT:*) return 1 ;; esac
  min="${OSRC_FANOUT_SPLIT_MIN:-3}"; case "$min" in ''|*[!0-9]*|0|1) min=3 ;; esac
  items="$(_osrc_fo_items "$2")"
  ind="$(printf '%s\n' "$items" | grep -c '^ind	')"; tot="$(printf '%s\n' "$items" | grep -c .)"
  [ "$ind" -ge "$min" ] || return 1
  f="$(_osrc_fo_split_path "$id")"
  mkdir -p "${f%/*}" 2>/dev/null || return 1
  printf '%s\n' "$items" | awk -F '\t' -v id="$id" '
    BEGIN { print "# one task per deliverable of job " id "; independent ones start together (plan start)" }
    NF >= 2 { n++; k = "d" n; printf "%s | %s%s\n", k, $2, ($1 == "dep" && prev != "" ? " | after=" prev : ""); prev = k }' > "$f.tmp" \
    && mv -f "$f.tmp" "$f" || { rm -f "$f.tmp"; return 1; }
  printf '%s %s' "$ind" "$tot"
}

# _osrc_fo_launch_nudge <job-id> <launch args...> -> the one-line split nudge (stderr), or nothing.
_osrc_fo_launch_nudge() {
  local id="$1" r; shift
  [ -n "$id" ] && [ "${OSRC_FANOUT_NUDGE:-1}" != 0 ] || return 0
  r="$(_osrc_fo_split_file "$id" "$(_osrc_fo_brief_text "$@")")" || return 0
  printf '>>>   FAN OUT: this one lane got %s independent deliverables (of %s listed); run them side by side instead: %s plan start split-%s %s\n' \
    "${r%% *}" "${r##* }" "$0" "$(printf '%s' "$id" | cut -c1-58)" "$(_osrc_fo_split_path "$id")" >&2
}

# _osrc_fo_session_nudge <start|send> [args...]: the brief arrives with
# `session start "<task>"` or `session send`; keyed by session name so supervise's EVENT underused sees the split too.
_osrc_fo_session_nudge() {
  local sub="${1:-}"; shift 2>/dev/null || return 0
  case "$sub" in start|send) [ $# -gt 0 ] && _osrc_fo_launch_nudge "${SESSION_NAME:-}" "$@" ;; esac
  return 0
}

# _wake_on_finish_hint <job-or-session-id> [launch args...] -> tell an agent caller how to be woken when
# this ends (moved from outsourcerer.sh). Agent harnesses (Claude Code, Codex) only take a turn on user
# input or when a background command they started exits, so a pushed event cannot wake them. A
# background `wait` can (issue #48). With launch args, the split nudge runs first (any caller).
_wake_on_finish_hint() {
  local _id="$1"; shift
  [ $# -eq 0 ] || _osrc_fo_launch_nudge "$_id" "$@"
  { [ -t 0 ] || [ -t 1 ]; } && return 0                  # a human at a terminal is watching already
  printf '>>>   WAKE   : to be told when it finishes, start NOW as a background command: %s wait %s   (Claude Code: Bash run_in_background=true; it returns when the run ends, with its output)\n' "$0" "$_id" >&2
}

# ---------------------------------------------------------------- live: EVENT underused

# _sv_uu_once <state-dir> <key> <now> [seconds] -> rc0 when <key> was not reported within the remind window.
_sv_uu_once() {
  local f="$1/underused.seen" rm last
  rm="${4:-${OSRC_SUPERVISE_UNDERUSED_REMIND:-1800}}"; case "$rm" in ''|*[!0-9]*) rm=1800 ;; esac
  last="$(awk -F '\t' -v k="$2" '$1 == k { v = $2 } END { print v + 0 }' "$f" 2>/dev/null)"
  [ -n "$last" ] && [ "$last" -gt 0 ] && [ $(( $3 - last )) -lt "$rm" ] && return 1
  { awk -F '\t' -v k="$2" -v c="$(( $3 - 86400 ))" '$1 != k && $2 + 0 >= c' "$f" 2>/dev/null; printf '%s\t%s\n' "$2" "$3"; } > "$f.tmp" \
    && mv -f "$f.tmp" "$f"
  return 0
}

# _sv_underused <owner-sid> <now> -> appends EVENT underused rows for this orchestrator (see header).
_sv_underused() {
  local sid="$1" now="$2" dir every last plan view ready nready active cap total id live=0 split="" key ref
  [ -n "$sid" ] && [ "${OSRC_SUPERVISE_UNDERUSED:-1}" != 0 ] || return 0
  dir="$OSRC_HOME/supervise/$sid"; mkdir -p "$dir" 2>/dev/null || return 0
  every="${OSRC_SUPERVISE_UNDERUSED_SECS:-120}"; case "$every" in ''|*[!0-9]*) every=120 ;; esac
  last="$(cat "$dir/underused.last" 2>/dev/null)"; case "$last" in ''|*[!0-9]*) last=0 ;; esac
  [ "$last" -eq 0 ] || [ $(( now - last )) -ge "$every" ] || return 0
  printf '%s\n' "$now" > "$dir/underused.last"
  # Plan work: ready tasks of this orchestrator's current plan, fewer active than the cap.
  # Only the orchestrator's OWN current plan: the machine-wide one may belong to someone else.
  if type _plan_owner_file >/dev/null 2>&1 && plan="$(_plan_current_line "$(_plan_owner_file "$sid")" 2>/dev/null)" \
     && [ -f "$(_plan_dir "$plan")/plan.json" ] && [ "$(_pa_get "$plan" mode 2>/dev/null)" != off ] && view="$(_task_view "$plan" 2>/dev/null)" && [ -n "$view" ]; then
    ready="$(printf '%s' "$view" | jq -r '[.[] | select(.derived == "ready") | .id] | join(" ")' 2>/dev/null)"
    nready="$(printf '%s' "$ready" | wc -w | tr -d ' ')"
    active="$(printf '%s' "$view" | jq -r '[.[] | select(.state == "running" or .state == "verifying")] | length' 2>/dev/null)"
    total="$(printf '%s' "$view" | jq -r 'length' 2>/dev/null)"
    cap="$(_osrc_fp_max_parallel "" "$total" 2>/dev/null)"
    if _ft_jq -e 'has("cash_cap")' "$(_plan_dir "$plan")/plan.json" >/dev/null 2>&1; then
      # A serial plan cannot use the suggested parallel launch.
      cap=1
    fi
    if [ "${nready:-0}" -gt 0 ] && [ "${cap:-0}" -gt 1 ] && [ "${active:-0}" -lt "$cap" ] \
       && OSRC_FACTORY_ROOT="${OSRC_FACTORY_ROOT:-.}" _osrc_fp_gate_can_run "$plan" >/dev/null 2>&1 \
       && _sv_uu_once "$dir" "plan:$plan:$ready" "$now"; then
      _sv_append underused "plan:$plan" "$nready ready task(s) wait ($ready) while $active of $cap lanes run; launch them together" \
        "$SCRIPT_PATH plan run $plan --once" supervise "$sid"
    fi
  fi
  # A running lane carrying several independent deliverables, with room to split. No owned lane has a
  # split file (the usual case): stop before any liveness probe (a tmux call per session costs).
  for id in $(ls -1 "$OSRC_HOME/owners/$sid" 2>/dev/null); do [ ! -s "$(_osrc_fo_split_path "$id")" ] || { split=x; break; }; done
  [ -n "$split" ] || return 0; split=""
  for id in $(ls -1 "$OSRC_HOME/owners/$sid" 2>/dev/null); do
    if [ -f "$OSRC_JOBS/$id/status" ]; then
      case "$(cat "$OSRC_JOBS/$id/status" 2>/dev/null)" in running|starting|launching) ;; *) continue ;; esac
    else tmux has-session -t "$id" 2>/dev/null || continue; fi   # a live session lane
    live=$((live + 1))
    [ -z "$split" ] && [ -s "$(_osrc_fo_split_path "$id")" ] || continue
    if [ -s "$OSRC_JOBS/$id/task_ref" ]; then
      ref="$(cat "$OSRC_JOBS/$id/task_ref")"
      if _plan_name_ok "${ref%%/*}" && _ft_jq -e 'has("cash_cap")' "$(_plan_dir "${ref%%/*}")/plan.json" >/dev/null 2>&1; then
        continue
      fi
    fi
    split="$id"
  done
  [ -n "$split" ] || return 0
  cap="$(_osrc_fp_max_parallel "" 2>/dev/null)"
  [ -n "$cap" ] && [ "$live" -lt "$cap" ] || return 0
  key="lane:$split"
  _sv_uu_once "$dir" "$key" "$now" 86400 || return 0   # said once: keeping the work in one lane is an answer
  _sv_append underused "$split" "one lane carries $(grep -c '^d[0-9]' "$(_osrc_fo_split_path "$split")") deliverables while $live of $cap lanes run; split them into parallel lanes" \
    "$SCRIPT_PATH plan start split-$(printf '%s' "$split" | cut -c1-58) $(_osrc_fo_split_path "$split")" supervise "$sid"
}
