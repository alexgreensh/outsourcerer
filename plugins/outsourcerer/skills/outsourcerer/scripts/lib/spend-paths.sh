# =============================================================================
# lib/spend-paths.sh — spend gate on the launch paths that bypassed it
#
# Each helper here closes a path where a model could start without the spend
# question (osrc-spend-attack lane, tests/test_spend_attack.sh):
#   * `session control relaunch` and `session effort` start a NEW process on the
#     recorded model; consent given to the original `session start` covered that
#     one command only, so the relaunch asks again.
#   * `session model NAME` switches a live TUI to another model through its picker.
#   * A Devin launch with no -m (`session start`, `continue`) passed an EMPTY
#     --model to the CLI, while the gate judged the lane's Free default. The launch
#     now uses exactly that default, so the judged id is the launched id.
# =============================================================================

# _osrc_dv_model_or_default <token> -> the Devin id to launch: the resolved token, or
# when none was given the lane's run-time Free default (the id the spend gate judges
# for an empty model). Never prints an empty id.
_osrc_dv_model_or_default() {
  local m; m="$(_devin_resolve_model "${1:-}")"
  [ -n "$m" ] || m="$(_devin_default_free_model 2>/dev/null)"
  printf '%s' "${m:-swe-2-high}"
}

# _osrc_session_lane <provider> -> the lane code the session spend gate bills, same
# chain as _osrc_session_spend_gate (native first, then token, else the raw name).
_osrc_session_lane() {
  local p="${1:-}" l
  l="$(_lane_by_native "$p" 2>/dev/null)"; [ -n "$l" ] || l="$(_lane_by_token "$p" 2>/dev/null)"
  printf '%s' "${l:-$p}"
}

# _osrc_session_relaunch_gated <pane> <provider> <model> <effort> -> spend-gate the
# relaunch exactly like a session start, then relaunch. A refusal dies before the
# pane is touched.
_osrc_session_relaunch_gated() {
  local OSRC_ACCOUNT="" OSRC_ACCOUNT_DIR=""
  case "$2" in
    cc|claude)
      _session_account_restore "$1" || {
        echo "session relaunch: cannot resolve the original account for $1. The pane is still running. To move it, stop it and start a new session with --account <name>." >&2
        return 1
      }
      # Keep the relaunching shell's config out of the billing check.
      local CLAUDE_CONFIG_DIR="$OSRC_ACCOUNT_DIR"
      if [ -n "$OSRC_ACCOUNT_DIR" ] && [ "${OSRC_CLAUDE_SESSIONS_DIR:-}" = "$HOME/.claude/sessions" ]; then
        local OSRC_CLAUDE_SESSIONS_DIR="$OSRC_ACCOUNT_DIR/sessions"
      fi ;;
  esac
  [ -n "${OSRC_SPEND_NEXT:-}" ] || OSRC_SPEND_NEXT="$(_osrc_q "$0") --spend-ok session control relaunch"
  _osrc_spend_gate "$(_osrc_session_lane "$2")" "$3" "$2" "session relaunch (a new process; consent covers one command)" || return 1
  _session_control_relaunch "$@"
}

# _session_relaunch_effort <provider> <model> <effort> — effort changes replace the pane
# process just like control relaunch, so they reuse the gated lifecycle path. Proven live,
# persisted, supervised and endpoint-verified before the caller records the effort event.
_session_relaunch_effort() {
  _osrc_session_relaunch_gated "$SESSION_NAME" "$1" "$2" "$3" >/dev/null
}

# _osrc_session_model_gate [NAME] -> `session model` refuses an excluded NAME, then
# spend-gates the switch. Devin's picker selects by search text, so the gate judges the
# exact NAME; with no NAME the picker's choice is unknown and the gate asks. The lane judged is the
# session's RECORDED provider (the TUI _managed_session_model drives); an explicit --provider that
# names another lane is refused, or it would bill-check one lane and switch another (rv F2).
_osrc_session_model_gate() {
  local name="${1:-}" prov
  [ -n "$name" ] && _exclude_refuse "$name" "session model"
  prov="$(_session_record "${SESSION_NAME:-}" 2>/dev/null | cut -f1)"
  if [ -n "$prov" ] && [ "${PROVIDER_EXPLICIT:-0}" = 1 ] && [ "$(_osrc_session_lane "${PROVIDER:-}")" != "$(_osrc_session_lane "$prov")" ]; then
    die "session model refused: --provider ${PROVIDER:-} does not match session '${SESSION_NAME:-}', which runs $prov. Nothing was switched. Drop --provider:  $(_osrc_q "$0") session model${name:+ $(_osrc_q "$name")}"
  fi
  prov="${prov:-${PROVIDER:-}}"
  [ -n "${OSRC_SPEND_NEXT:-}" ] || OSRC_SPEND_NEXT="$(_osrc_q "$0") --spend-ok session model${name:+ $(_osrc_q "$name")}"
  _osrc_spend_gate "$(_osrc_session_lane "$prov")" "$name" "$prov" "session model switch"
}
# _osrc_or_member_gate <model> -> delegate_cc / delegate_codex judge EVERY OpenRouter chain member
# before launching it. route_delegate showed (and the user consented to) one model; on a transport
# failure the chain escalates to the next metered model, which must be judged and shown too, so a
# consent bound to the first model never covers a different one (torture-room arch F6).
_osrc_or_member_gate() {
  [ -n "${OSRC_SPEND_NEXT:-}" ] || OSRC_SPEND_NEXT="$(_osrc_q "$0") --spend-ok run -m $(_osrc_q "${1:-}")"
  _osrc_spend_gate or "${1:-}" openrouter "OpenRouter chain model ${1:-} (consent names one model)"
}

# _osrc_session_send_model_gate <text> -> `session send "/model X"` drives the same TUI picker as
# `session model X`, so it passes the same gate (live-test F3). The first token is matched in any
# case after leading blanks. One plain id after it is gated as `session model <id>` on the session's
# recorded provider; no id or anything else after /model is refused (the pick would be unknown).
_osrc_session_send_model_gate() {
  local t="${1:-}" arg rest
  t="${t#"${t%%[![:space:]]*}"}"
  case "$t" in /[Mm][Oo][Dd][Ee][Ll]|/[Mm][Oo][Dd][Ee][Ll][[:space:]]*) ;; *) return 0 ;; esac
  read -r _ arg rest <<<"$t"
  case "$arg" in ''|*[!A-Za-z0-9._:/@-]*) arg="" ;; esac
  [ -n "$arg" ] && [ -z "$rest" ] || die "session send refused: text starting with /model switches the model with no spend check. Nothing was typed. Use:  $0 session model <name>"
  _osrc_session_model_gate "$arg"
}

# _osrc_take_spend_ok <args...> -> _OSRC_ARGS = args without any --spend-ok before `--` (each one
# sets OSRC_SPEND_OK=1). `loop verify|escalate|resume --spend-ok` then consent like a leading flag.
_osrc_take_spend_ok() {
  _OSRC_ARGS=(); local dd=0 a
  for a in "$@"; do
    if [ "$dd" = 0 ] && [ "$a" = --spend-ok ]; then OSRC_SPEND_OK=1; continue; fi
    [ "$a" = -- ] && dd=1; _OSRC_ARGS+=("$a")
  done
  return 0
}
# _osrc_loop_needs_approval <shape> <lid> <ldir> <attempt> <next> -> rc0 when the attempt never ran
# because a spend/cap gate refused it: the attempt exited nonzero (attempt-N.rc) AND its output ENDS
# with the gate's own EVENT approval / NEXT / "ERROR: spend gate" lines, or the fail-closed lib
# refusal. A delegate that prints such lines while it works is followed by the run's own output or
# exits 0, so a completed attempt is never read as unlaunched and re-run (rv F8).
# The loop then stops as needs-approval with one EVENT + NEXT: no check graded, no attempt counted
# (resume re-runs it), no escalation, no receipt for a run that did not launch (live-test F5).
_osrc_loop_needs_approval() {
  local out="$3/attempt-$4.out" ev t
  [ -s "$3/attempt-$4.rc" ] || return 1
  t="$(grep -av '^[[:space:]]*$' "$out" 2>/dev/null | tail -3)"
  case "$t" in
    *"spend/cap gate library "*" missing or damaged"*) case "$(tail -1 <<<"$t")" in *"missing or damaged"*) ;; *) return 1 ;; esac
      ev="EVENT approval loop 0 spend gate library damaged" ;;
    "EVENT approval "*$'\n'"NEXT "*$'\n'"ERROR: spend gate"*) ev="$(head -1 <<<"$t")" ;;
    *) return 1 ;;
  esac
  echo "[loop $1] $2: attempt $4 was not launched: a spend/cap gate needs your approval (nothing spent, no attempt counted). Approve with --spend-ok on the loop; each attempt's consent binds to that attempt's own lane/model." >&2
  if [ "$1" = escalate ]; then
    echo "[loop escalate] --spend-ok covers only the rungs you named at launch. On resume it covers the saved rung only (${RUNGS[$rung]})." >&2
  fi
  printf 'needs approval: %s\n' "${ev#EVENT approval * * }" > "$3/last_fail" 2>/dev/null || true
  printf '%s\n' "$(( $4 - 1 ))" > "$3/attempt" 2>/dev/null || true
  _osrc_event approval "loop:$2" "${ev#EVENT approval * * }" "$5" spend
}

# _osrc_fanout_preflight <verb> -> bg's route preflight (spend, cap, dispatch) once per distinct
# provider|model the fanout members resolve to (same precedence as the launch loop: -m > --route >
# agent frontmatter > lane default), BEFORE any job is minted. One refusal refuses the whole fanout
# with its EVENT/NEXT, instead of "all N launched" and N exit-nonzero jobs (live-test F6). Reads the
# caller's labels/a_model/a_prov/g_model/g_prov/route_spec. Pairs approved at an interactive prompt
# consent their members (each member's marker binds to its own pair).
_osrc_fanout_preflight() {
  local verb="$1" i m p r seen=" " flag="${OSRC_SPEND_OK:-0}" asked=0 eng="$SCRIPT_PATH"
  # The engine itself, even when it was sourced (SCRIPT_PATH is then the sourcing script).
  [ -f "${_OSRC_FACTORY_DIR:-}/outsourcerer.sh" ] && eng="$_OSRC_FACTORY_DIR/outsourcerer.sh"
  for i in "${!labels[@]}"; do
    m="$g_model"; [ -z "$m" ] && [ -n "$route_spec" ] && m="$(_route_match "${labels[$i]}" "$route_spec")"
    [ -z "$m" ] && m="${a_model[$i]}"
    p="${g_prov:-${a_prov[$i]}}"
    case "$seen" in *" ${p:-$PROVIDER}|$m "*) continue ;; esac; seen="$seen${p:-$PROVIDER}|$m "
    # local lanes never spend (the same short-circuit fanout's cloud pre-ack uses)
    case "${p:-$PROVIDER}:$m" in local:*|*:ollama:*|*:lmstudio:*|*:lms:*|*:local|*:local:*) _token_preflight local || die "fanout: cannot enforce token cap"; continue ;; esac
    local -a _pf_provider=() _pf_spend=() _pf_args=("$verb")
    { [ -n "$p" ] || [ "${PROVIDER_EXPLICIT:-0}" = 1 ]; } && _pf_provider=(--provider "${p:-$PROVIDER}")
    [ "$flag" = 1 ] && _pf_spend=(--spend-ok)
    [ -n "$m" ] && _pf_args+=(-m "$m"); _pf_args+=("fanout preflight")
    r="$(OSRC_SPEND_OK= OUTSOURCERER_DEPTH=0 OSRC_PROVIDER_ARG="${OSRC_PROVIDER_ARG:-0}" OSRC_PROVIDER_INJECTED="$(( ${#_pf_provider[@]} / 2 ))" \
         OSRC_SPEND_NEXT="${OSRC_SPEND_NEXT:-}" _osrc_bg_preflight "$eng")" \
      || die "fanout: refusing to launch -- member ${labels[$i]} (${p:-$PROVIDER}${m:+ / $m}) failed the route preflight (spend/cap/dispatch, see above). Nothing was started."
    _token_preflight "${r%%|*}" || die "fanout: cannot enforce token cap for ${labels[$i]}"
    [ "$(printf '%s' "$r" | cut -d'|' -f5)" = 1 ] && asked=1
  done
  [ "$asked" = 1 ] && OSRC_SPEND_OK=1
  return 0
}

# Per-task factory consent (torture-room arch F5, exact). `task add --spend-ok -m X` records X on
# the task (a protected field: a tasks file or plan JSON cannot set it), and the confirmation names
# X. Dispatch forwards --spend-ok only while the task still dispatches on exactly X; a retry or
# escalation onto another model asks again. A command-level --spend-ok keeps the first-task bind.
_osrc_task_spend_record() {  # <plan> <tid> <model>
  [ -n "${3:-}" ] || { echo "outsourcerer: task add --spend-ok needs -m <model>: consent covers exactly the id it names. $2 was added without consent." >&2; return 1; }
  _task_update "$1" "$2" '.spend_ok = $m' --arg m "$3" >/dev/null 2>&1 || return 1
  printf '>>> [spend] consent recorded for %s on task %s (this id only; any other model it dispatches on asks again).\n' "$3" "$2" >&2
}
_osrc_task_spend_own() {  # <task-json> <dispatch-model> -> rc0 when the task's own consent covers it
  _OSRC_TASK_OWN_CONSENT=0
  [ -n "${2:-}" ] && [ "$(printf '%s' "$1" | jq -r '.spend_ok // ""' 2>/dev/null)" = "$2" ] || return 1
  _OSRC_TASK_OWN_CONSENT=1
}

# _osrc_codex_custom_provider -> rc0 when a Codex config file Codex would read here sends requests
# to anything but the built-in OpenAI provider: a model_provider (top level or in the selected
# profile) other than "openai", or an openai_base_url. Interactive Codex sessions load that file,
# so a ChatGPT login says nothing about who bills them. Looks at $CODEX_HOME, the system config
# and any .codex/config.toml from the current folder up. Errs toward yes.
_osrc_codex_custom_provider() {
  local f d="$PWD"
  local -a files
  files=("${CODEX_HOME:-$HOME/.codex}/config.toml" "${OSRC_CODEX_SYSTEM_CONFIG:-/etc/codex/config.toml}")
  while [ -n "$d" ] && [ "$d" != / ]; do files+=("$d/.codex/config.toml"); d="${d%/*}"; done
  for f in "${files[@]}"; do
    [ -f "$f" ] || continue
    awk '
      function val(s){ sub(/^[^=]*=[ \t]*/,"",s)
        if(s ~ /^"/){ s=substr(s,2); sub(/".*$/,"",s) } else if(s ~ /^\047/){ s=substr(s,2); sub(/\047.*$/,"",s) }
        else sub(/[ \t]*(#.*)?$/,"",s); return s }
      { sub(/\r$/,""); sub(/^[ \t]+/,"") }
      /^#/ || /^$/ { next }
      /^\[/ { sec=$0; sub(/^\[+[ \t]*/,"",sec); sub(/[ \t]*\].*$/,"",sec); gsub(/["\047 \t]/,"",sec); next }
      /=/ { k=$0; sub(/[ \t]*=.*$/,"",k); gsub(/["\047 \t]/,"",k); if(sec!="") k=sec "." k
        if(k=="profile") prof=val($0)
        if(k ~ /(^|\.)(model_provider|openai_base_url)$/) set[k]=val($0) }
      function hit(pre,  p,u){ p=set[pre "model_provider"]; u=set[pre "openai_base_url"]
        return ((p!="" && p!="openai") || u!="") }
      END{ exit !(hit("") || (prof!="" && hit("profiles." prof "."))) }' "$f" && return 0
  done
  return 1
}

_OSRC_LIBEND_SPENDPATHS=1   # last line: the loader proves this lib loaded whole (_osrc_spend_libs_ok)

# _osrc_dv_model_verify <pane> <gated-id> [mark] -> Devin's picker selects by fuzzy search text, so
# after the switch read which model the session now shows (the observer adapter, else the last
# catalog id on the pane) and compare it with the id the gate judged. On a mismatch it
# switches back to the recorded model; rc0 only when the gated id is confirmed.
# [mark] is _osrc_pane_mark taken before the switch keys were sent. With it, a footer an earlier
# switch left on screen is never taken for this switch's pick: first the lines written at or after
# the marked row are read, then (when they hold no catalog id) _osrc_pane_new compares the footer
# ids on the visible pane with the mark's copy, which covers a full history and a frame repainted
# on the same rows.
_osrc_dv_model_verify() {
  local pane="$1" want seen="" ids i prev undone="" mark="${3:-}"
  want="$(printf '%s' "${2:-}" | tr '[:upper:]' '[:lower:]')"
  ids="$(_catalog_load dv 2>/dev/null | tr '[:upper:]' '[:lower:]')"
  for i in 1 2 3; do
    sleep 1
    seen="$(_session_model_observe dv "tmux:$pane" "${SESSION_NAME:-}" 2>/dev/null | tr '[:upper:]' '[:lower:]')"
    [ "$seen" = unknown ] && seen=""
    if [ -z "$seen" ]; then
      seen="$(_osrc_pane_since "$pane" "$mark" | _osrc_dv_pane_id "$ids")"
      [ -n "$seen" ] || [ -z "$mark" ] || seen="$(_osrc_pane_new "$pane" "$mark" "$ids")"
    fi
    [ "$seen" = "$want" ] && return 0
  done
  prev="$(_session_record "${SESSION_NAME:-}" 2>/dev/null | cut -f2)"
  if [ -z "$seen" ]; then
    # Unreadable: put the pane back on the model the session record names, so the record (which the
    # send, cap and watcher gates judge) never trails a model the pane may be running.
    # An open prompt stops the way back too: say so, never "undone".
    if [ -n "$prev" ]; then
      if _session_model_restore_devin "$pane" "$prev" >/dev/null 2>&1; then undone=" and was undone (back to $prev)"; else undone=" and could NOT be undone (back to $prev)"; fi
    fi
    echo "ERROR: session model: could not read which model the Devin picker selected, so the switch to $2 is UNVERIFIED${undone} (a fuzzy match can land on a paid sibling). Check now:  $0 session read   and stop the session if it shows another model." >&2
    return 1
  fi
  echo "ERROR: session model: the Devin picker selected $seen, not $2 (the model the spend gate judged).${prev:+ Switching back to $prev.} Re-run with the exact id:  $0 session model <id>" >&2
  [ -z "$prev" ] || _session_model_restore_devin "$pane" "$prev" >/dev/null 2>&1 ||
    echo "ERROR: session model: switching back to $prev did not go through; the session may still run $seen." >&2
  return 1
}
# _osrc_dv_pane_id <ids> -> the last catalog id (lowercase) on the last 3 non-blank lines of stdin.
_osrc_dv_pane_id() {
  local t seen=""
  for t in $(grep -v '^[[:space:]]*$' | tail -3 | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9._:/\n-' ' '); do
    grep -qxF -- "$t" <<<"$1" && seen="$t"
  done
  printf '%s' "$seen"
}

# _osrc_pane_mark <pane> -> nothing on an alternate-screen pane (a full-screen TUI redraws in place)
# or when tmux cannot say; else two parts: line 1 is the absolute line the cursor is on (history
# lines + cursor row), or "-" once the history is full (lines then drop off the top, so a row number
# no longer follows the text); the lines after it are the visible pane as it is now.
_osrc_pane_mark() {
  local f alt hist cy lim row
  f="$(tmux display-message -p -t "$1" '#{alternate_on} #{history_size} #{cursor_y} #{history_limit}' 2>/dev/null)" || return 0
  read -r alt hist cy lim <<EOF
$f
EOF
  [ "$alt" = 0 ] || return 0
  case "$hist" in ''|*[!0-9]*) return 0 ;; esac
  case "$cy" in ''|*[!0-9]*) return 0 ;; esac
  row="$(( hist + cy ))"
  case "$lim" in ''|*[!0-9]*) row=- ;; esac
  [ "$row" = - ] || [ "$hist" -lt "$lim" ] || row=-
  printf '%s\n%s' "$row" "$(tmux capture-pane -p -t "$1" 2>/dev/null)"
}
# _osrc_pane_since <pane> [mark] -> the pane's text from the marked row to the bottom (the whole
# visible pane when there is no mark). Lines that scrolled into history since the mark are included.
# Nothing when the mark has no row or the history is full now (the row no longer follows the text).
_osrc_pane_since() {
  local h lim row="${2%%$'\n'*}"
  [ -n "${2:-}" ] || { tmux capture-pane -p -t "$1" 2>/dev/null; return 0; }
  case "$row" in ''|*[!0-9]*) return 0 ;; esac
  h="$(tmux display-message -p -t "$1" '#{history_size} #{history_limit}' 2>/dev/null)"
  lim="${h#* }"; h="${h%% *}"
  case "$h$lim" in ''|*[!0-9]*) return 0 ;; esac
  [ "$h" -lt "$lim" ] || return 0
  tmux capture-pane -p -t "$1" -S "$(( row - h ))" -E - 2>/dev/null
}
# _osrc_pane_new <pane> <mark> <ids> -> the model id a footer drawn since the mark names, or nothing.
# Only footer lines count ("model: <id>", after any leading border or blank, id in the catalog); a
# line that merely holds an id, such as the typed filter echoed in a prompt or search box, never
# does. It prints the last footer id on the pane now only when the mark's copy showed a footer and
# none of that copy's footers named this id: the pane must have moved from another model to it.
# A footer that was already on screen, repainted or reprinted with a changed counter, spinner or
# clock next to it, reads as nothing, and so does a re-assert of the model already shown.
_osrc_pane_new() {
  local snap="" sep=$'\001osrc-pane-mark'
  case "$2" in *$'\n'*) snap="${2#*$'\n'}" ;; esac
  { printf '%s\n%s\n%s\n%s\n' "${3:-}" "$sep" "$snap" "$sep"; tmux capture-pane -p -t "$1" 2>/dev/null; } |
    LC_ALL=C awk -v sep="$sep" '$0 == sep { part++; next }
      part == 0 { if ($0 != "") cat[tolower($0)] = 1; next }
      { l = tolower($0); if (!match(l, /^[^a-z0-9]*model:[ \t]*/)) next
        t = substr(l, RSTART + RLENGTH); sub(/[^a-z0-9._:\/-].*$/, "", t)
        if (t == "" || !(t in cat)) next
        if (part == 1) { was[t] = 1; last0 = t } else last1 = t }
      END { if (last1 != "" && last0 != "" && !(last1 in was)) print last1 }'
}

# _osrc_escalate_spend_ok <rung> -> "--spend-ok" for an escalate rung the user NAMED on the command
# line (every --ladder rung, or the -m first rung), else nothing. Consent given with --spend-ok binds
# to the models the user listed; a default/env ladder rung they never named asks its own gate (rv F9).
# Reads cmd_loop_escalate's ladder_arg / model (dynamic scope).
_osrc_escalate_spend_ok() {
  [ "${OSRC_SPEND_OK:-0}" = 1 ] || return 0
  if [ -n "${ladder_arg:-}" ] || { [ -n "${model:-}" ] && [ "${1:-}" = 0 ]; }; then printf '%s' --spend-ok; fi
}
