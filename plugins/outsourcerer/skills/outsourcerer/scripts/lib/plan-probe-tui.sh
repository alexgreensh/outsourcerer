#!/usr/bin/env bash
# plan-probe-tui.sh — reads a harness's own usage screen for the Mission Control plans card.
# Devin prints its daily and weekly meters on `/usage`; Droid prints whether the account has a
# Factory plan in its start banner. Neither CLI has a command that prints them, so the probe opens
# the TUI in a private tmux server (-L, -f /dev/null) in a scratch folder under $OSRC_HOME, reads
# the screen and closes it. Nothing is sent to a model, so a read costs no usage.
# Sourced by outsourcerer.sh; defines functions only.

# _osrc_probe_tui_screen <id> <ready-re> <keys> <done-re> <cmd...> -> the screen text once <done-re>
# shows; rc1 on timeout. <keys> is typed (then Enter) once <ready-re> shows; empty types nothing.
_osrc_probe_tui_screen() {
  local id="$1" ready="$2" keys="$3" done_re="$4" sock cwd secs end scr typed=0 trusted=0
  shift 4
  command -v tmux >/dev/null 2>&1 || return 1
  sock="${OSRC_PROBE_TMUX_PREFIX:-osrc-probe}-$id-$$"
  cwd="$(_osrc_probe_dir)/$id-cwd"; mkdir -p "$cwd" 2>/dev/null || return 1
  secs="${OSRC_PROBE_TUI_SECS:-25}"; case "$secs" in ''|*[!0-9]*) secs=25 ;; esac
  local KEYCARD_CMD=() _KEYCARD=""; _keycard_vector "$id" || return 1
  TMUX='' tmux -u -L "$sock" -f /dev/null new-session -d -s plans -x 160 -y 60 -c "$cwd" "${KEYCARD_CMD[@]}" "$@" 2>/dev/null || return 1
  end=$(( $(date +%s) + secs ))
  while [ "$(date +%s)" -lt "$end" ]; do
    sleep 1
    scr="$(TMUX='' tmux -L "$sock" capture-pane -p -t plans 2>/dev/null)" || break
    if grep -Eq "$done_re" <<<"$scr"; then
      sleep "${_OSRC_PROBE_SETTLE:-1}"; scr="$(TMUX='' tmux -L "$sock" capture-pane -p -t plans 2>/dev/null)"
      TMUX='' tmux -L "$sock" kill-server 2>/dev/null
      printf '%s\n' "$scr"; return 0
    fi
    if [ "$trusted" = 0 ] && grep -Eq 'Do you trust|Trust this folder' <<<"$scr"; then
      TMUX='' tmux -L "$sock" send-keys -t plans Enter 2>/dev/null; trusted=1; continue
    fi
    if [ "$typed" = 0 ] && [ -n "$keys" ] && grep -Eq "$ready" <<<"$scr"; then
      TMUX='' tmux -L "$sock" send-keys -t plans -l "$keys" 2>/dev/null; sleep 1
      TMUX='' tmux -L "$sock" send-keys -t plans Enter 2>/dev/null; typed=1
    fi
  done
  TMUX='' tmux -L "$sock" kill-server 2>/dev/null
  return 1
}

# Devin: the composer reads "Ask Devin ..." once the TUI is up; `/usage` then prints both meters.
_osrc_probe_devin_screen() {
  _osrc_probe_tui_screen devin 'Ask Devin' '/usage' 'Weekly[^%]*% used' devin
}

# Droid: the start banner ends with the mode line; "No plan yet" is drawn right under it a moment
# later when the account has none, so the read waits a little after the mode line shows.
_osrc_probe_droid_screen() {
  _OSRC_PROBE_SETTLE=3 _osrc_probe_tui_screen droid '' '' 'No plan yet|allow reversible|Auto \(' droid
}
