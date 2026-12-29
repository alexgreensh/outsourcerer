#!/usr/bin/env bash
# lib/firstrun.sh: the one-time hello at the top of the first `brief` (the session-start handshake).
#
# A new user used to get a wall of lanes, raw limit tokens and caveats, then a driving-mode question,
# before seeing a single job. The hello comes first, once per state home: one line of what this is,
# one offer of a free read-only first job on the best free lane they already have (or the one command
# that adds one), and whether the bare `outsourcerer` command is on PATH. The AGENT line tells the
# orchestrator to make that offer BEFORE asking the driving-mode question.
#
# Shown once: the marker $OSRC_HOME/first-run-shown is written after printing. When the state home is
# not writable (a sandboxed shell) the marker cannot be written, so the hello may repeat; that is the
# honest failure direction (a repeat, never a silent skip). OSRC_FIRST_RUN=0 turns it off.

_osrc_first_run_marker() { printf '%s/first-run-shown' "$OSRC_HOME"; }

# _osrc_first_run_lane "<ready-lanes>" -> "<label>|<provider>" for the best free lane, or rc1.
# Preference: keyless Gemini, Codex (ChatGPT plan), Devin's included models, a local model. Each pick
# is re-checked against the spend gate's own billing table, so a lane that would bill cash is never
# offered as free.
_osrc_first_run_lane() {
  local l=" ${1:-} " pick
  for pick in "gemini=keyless|Gemini (keyless)|gm" "codex=|Codex (your ChatGPT plan)|codex" \
              "devin=|Devin (plan-included model)|devin" "local=|your local model|local"; do
    case "$l" in *" ${pick%%|*}"*) ;; *) continue ;; esac
    local rest="${pick#*|}" prov="${pick##*|}" b
    b="$(osrc_lane_billing "$prov" 2>/dev/null)"
    case "$b" in subscription|free) printf '%s|%s\n' "${rest%|*}" "$prov"; return 0 ;; esac
  done
  return 1
}

# _osrc_first_run_hello "<ready-lanes>" -> prints the hello and records it, once. Never fatal.
_osrc_first_run_hello() {
  [ "${OSRC_FIRST_RUN:-1}" = "0" ] && return 0
  local m; m="$(_osrc_first_run_marker)"
  [ -e "$m" ] && return 0
  local pick label prov task
  task='Map this repo for a newcomer: what it does, the main entry points, how to run the tests, and the 3 files to read first. Read-only, do not change anything.'
  printf '== welcome to outsourcerer (first run) ==\n'
  printf 'I hand work to the other AI tools you already have, so your Claude limit lasts longer.\n'
  if pick="$(_osrc_first_run_lane "${1:-}")"; then
    label="${pick%|*}"; prov="${pick#*|}"
    printf 'free first job: want %s to map this repo while we talk? Read-only, $0 cash, a few minutes.\n' "$label"
    printf 'AGENT: offer this first job BEFORE the driving-mode question. On yes run: %s bg --provider %s explore %s\n' "$(_osrc_q "$0")" "$prov" "$(_osrc_q "$task")"
    printf '  then arm `%s supervise` and show the map when it lands. No --spend-ok: a lane that would bill cash refuses instead of charging.\n' "$0"
  else
    printf 'no free helper found yet. Codex (ChatGPT plan) or Gemini (Antigravity) unlock free handoffs; `%s doctor` shows what to add.\n' "$0"
  fi
  if command -v outsourcerer >/dev/null 2>&1 && _osrc_launcher_ours "$(command -v outsourcerer)" 2>/dev/null; then :
  elif _osrc_launcher_ours "$HOME/.local/bin/outsourcerer" 2>/dev/null; then :
  else
    printf 'terminal command: `outsourcerer` is not installed yet. Offer: %s install-cli  (a tiny launcher in ~/.local/bin; never overwrites anything it did not write)\n' "$0"
  fi
  printf -- '---\n'
  { _mkdir_private "$OSRC_HOME" && ( umask 077; date -u +%Y-%m-%dT%H:%M:%SZ > "$m" ); } 2>/dev/null || true
  return 0
}
