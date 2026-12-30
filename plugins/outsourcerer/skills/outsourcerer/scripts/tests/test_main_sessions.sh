#!/usr/bin/env bash
# Offline main-session lifecycle. All tmux calls hit this shell function.
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
T="$(mktemp -d "${TMPDIR%/}/.main-sessions.XXXXXX")" || exit 1
trap 'rm -rf "$T"' EXIT
export HOME="$T" OSRC_HOME="$T/state" OSRC_SOURCED=1 OSRC_CC_SPAWN_PROBE_TICKS=0
export OSRC_CLAUDE_SESSIONS_DIR="$T/peers" OSRC_SEND_VERIFY_SECS=1 OSRC_MODELS_AUTO_REFRESH=0
unset CLAUDE_CODE_SESSION_ID CLAUDECODE CODEX_THREAD_ID CI TMUX TMUX_PANE OUTSOURCERER_DEPTH
mkdir -p "$OSRC_HOME/hub/doors" "$T/work space" "$T/peers"
set --
. "$HERE/../outsourcerer.sh" || exit 1

fail() { echo "FAIL $*" >&2; exit 1; }
pass() { echo "PASS $*"; }
refuse() { if cmd_fleet "$@" >"$T/out" 2>&1; then fail "accepted fleet $1"; fi; }
claude() { return 1; }
_rules_terminal() { return 1; }
_osrc_disk_session_gate() { return 0; }
_osrc_account_select() { :; }
_osrc_session_limit_gate() { echo limit >>"$T/trace"; }
_osrc_session_cap_gate() { echo cap >>"$T/trace"; }
_osrc_session_spend_gate() {
  [ "${OSRC_SPEND_OK:-0}" = 0 ] || die 'unexpected spend consent'
  echo spend >>"$T/trace"
  [ ! -e "$T/refuse" ] || die 'spend denied'
}
_cloud_disclose() { echo disclosure >>"$T/trace"; }
_session_launch_liveness_check() { :; }
_session_assert_model_pinnable() { :; }
_heartbeat_arm_verify() { return 2; }
_osrc_session_cap_send() { :; }
_fleet_cc_peer_observations() { if [ -f "$T/peer" ]; then cat "$T/peer"; else echo '[]'; fi; }
_pid_start_identity() { cat "$T/birth"; }
_osrc_lane_self() { return 1; }
_osrc_hub_lane_for_raw() { jq -cn --arg id "$1" '{id:$id,short:$id}'; }
_external_session_observations() { echo '[]'; }
have() { case "$1" in t3) return 1 ;; *) command -v "$1" >/dev/null ;; esac; }
tmux() {
  case "$1" in
    -S) if [ -e "$T/blocked" ]; then echo "error connecting to /mock (Operation not permitted)" >&2
        else echo "no server running on /mock" >&2; fi; return 1 ;;
    new-session)
      printf '%s\n' "$4" >"$T/live"
      printf '%s\n' "$@" >"$T/argv"
      echo start >>"$T/trace"
      : >"$T/draft"; : >"$T/history"; echo "%8" ;;
    has-session) [ -s "$T/live" ] ;;
    display-message)
      [ -s "$T/live" ] && [ ! -e "$T/blocked" ] || return 1
      case "${!#}" in
        *pane_dead*pid*) printf '%%8 0 %s /mock\n' "$$" ;;
        *pane_pid*) echo "$$" ;;
        *pane_tty*) echo /dev/ttys001 ;;
        *session_name*) cat "$T/live" ;;
        *socket*) echo /mock ;;
        *command*) echo claude ;;
        *) return 1 ;;
      esac ;;
    list-panes)
      if [ "$2" = -s ]; then echo "%8"; [ ! -e "$T/split" ] || echo "%9"
      elif [ -s "$T/live" ]; then printf '%%8 %s /mock\n' "$$"; fi ;;
    capture-pane)
      if [ -e "$T/menu" ]; then cat "$HERE/fixtures/screen/cc-menu-composer-unsent.ansi"; return; fi
      cat "$T/history"
      [ ! -e "$T/busy" ] || echo "esc to interrupt"
      printf '────────────────────────────\n❯ '; cat "$T/draft"; printf '\n────────────────────────────\n' ;;
    load-buffer) cat >"$T/buffer" ;;
    paste-buffer)
      echo paste >>"$T/keys"; cat "$T/buffer" >"$T/draft"
      [ ! -e "$T/race" ] || : >"$T/menu" ;;
    send-keys)
      echo "$*" >>"$T/keys"
      case "${!#}" in
        /exit) printf /exit >"$T/draft" ;;
        Enter)
          if [ "$(cat "$T/draft")" = /exit ]; then : >"$T/live"
          elif [ ! -e "$T/drop" ]; then cat "$T/draft" >>"$T/history"; echo >>"$T/history"; fi
          : >"$T/draft" ;;
        *) echo unexpected >>"$T/keys"; return 1 ;;
      esac ;;
    kill-session) [ "$3" = "=$(cat "$T/live")" ] || return 1; : >"$T/live" ;;
    *) return 1 ;;
  esac
}

echo original >"$T/birth"
# Optional negative controls for the later mutation run. Each value must turn its
# corresponding PASS into a failure, with the same isolated inputs.
case "${OSRC_TEST_MAIN_BREAK:-}" in
  admission) _osrc_session_spend_gate() { echo spend >>"$T/trace"; } ;;
  display) _main_hub_lane() { cat; } ;;
  queue) _main_drain() { :; } ;;
  landing) _osrc_send_verify_screen() { return 0; } ;;
  ownership) _main_adopt() { return 0; } ;;
  cleanup) _main_abort() { return 0; } ;;
  peer) _main_peer_proof() { return 1; } ;;
esac
n='🌱 Main $(false)'
printf 'Read HANDOVER.md\nTake over.\n' >"$T/brief"
open() { cmd_fleet open "$n" --dir "$T/work space" --brief "$T/brief" -m opus "$@"; }
: >"$T/refuse"
if open; then fail 'spend refusal'; fi
[ ! -s "$T/live" ] && grep -q spend "$T/trace" || fail 'gates before launch'
rm "$T/refuse"
OSRC_JOB_DIR="$T/job" refuse open "$n" --dir "$T" work
OUTSOURCERER_DEPTH=1 refuse open "$n" --dir "$T" work
refuse open "$n" --dir "$T" work --as closed
refuse open "$n" --dir "$T" --brief "$T/brief" extra
refuse open "$n" --dir "$T" '-----BEGIN PRIVATE KEY-----'
[ ! -s "$T/live" ] || fail 'refusals opened a pane'
pass 'worker, job, spend, secret, argument and closed-door refusals'

: >"$T/state/hub/doors/helper"
open --as helper >"$T/open" || fail 'open'
id="$(cat "$T/live")"
[[ "$id" =~ ^main-[a-f0-9]{32}$ ]] && grep -Fq "tmux attach -t $id" "$T/open" || fail 'attach'
grep -q 'permission-mode default' "$T/argv" && grep -q 'model opus' "$T/argv" &&
  ! grep -Eq 'strict-mcp|dangerously|bypass' "$T/argv" || fail 'normal Claude setup'
[ "$(tail -5 "$T/trace" | paste -sd ' ' -)" = 'limit cap spend disclosure start' ] || fail 'gate order'
[ -f "$OSRC_HOME/owners/fleet-door.helper/$id" ] || fail owner
_osrc_approver_policy_set _default safe || fail 'worker policy fixture'
[ "$(_osrc_approver_policy_get "$id")" = off ] || fail 'inherited worker approvals'
grep -q 'assistant wording' "$T/history" && grep -q 'Take over.' "$T/history" || fail 'brief and source'
refuse open "$n" --dir "$T" again
[ "$id" = "$(cat "$T/live")" ] || fail 'duplicate replaced original'
cmd_fleet ls --json | jq -e --arg n "$n" 'any(.items[]; .main.name==$n and .main.opener=="door.helper")' >/dev/null || fail ls
cmd_fleet show "$n" --json | jq -e '.main.purpose=="Read HANDOVER.md" and .main.state=="open" and .main.opened_at' >/dev/null || fail show
_osrc_hub_lane_for "$id" '{}' | jq -e '.main.opener=="door.helper" and .main.purpose=="Read HANDOVER.md"' >/dev/null || fail hub
pass 'normal named main, delivery, duplicate exclusion, owner and both displays'

: >"$T/keys"; : >"$T/busy"
got="$(cmd_fleet tell "$n" 'literal $(false)' --as helper)"; grep -q queued <<<"$got" || fail queue
refuse stop "$n"
rm "$T/busy"; printf 'my draft' >"$T/draft"
_main_locked tick || fail tick
refuse stop "$n"
[ "$(cat "$T/draft")" = 'my draft' ] || fail 'draft lost'
: >"$T/draft"; : >"$T/menu"
_main_locked tick || fail 'menu tick'
refuse stop "$n" --force
OSRC_DOOR=helper refuse stop "$n" --force
[ ! -s "$T/keys" ] || fail 'typed while busy, draft, menu or forced by a door'
rm "$T/menu"
_main_locked tick || fail delivery
got="$(cmd_fleet sent "$n" | grep -F 'literal $(false)')"; grep -q 'door.helper.*landed' <<<"$got" || fail history
[ "$(grep -Fc 'literal $(false)' "$T/history")" = 1 ] || fail 'duplicate or changed message'
pass 'busy, draft and permission blockers, then exactly one attributed delivery'

: >"$T/keys"; : >"$T/race"
refuse tell "$n" 'race with approval'
! grep -q Enter "$T/keys" || fail 'menu opened between paste and Enter'
rm "$T/menu" "$T/race"; : >"$T/draft"
: >"$T/drop"; refuse tell "$n" 'no reaction'; rm "$T/drop"
got="$(cmd_fleet sent)"; grep -q 'not delivered.*no reaction' <<<"$got" || fail 'unproved submission reported as landed'
pass 'prompt race and unverified landing never succeed'

: >"$OSRC_HOME/owners/fleet-door.helper/sibling"
CLAUDE_CODE_SESSION_ID=next cmd_fleet adopt "$n" || fail adopt
[ -e "$OSRC_HOME/owners/next/$id" ] && [ -e "$OSRC_HOME/owners/fleet-door.helper/sibling" ] || fail 'adopt moved siblings'
: >"$T/split"; refuse stop "$n"; rm "$T/split"
: >"$T/busy"; cmd_fleet tell "$n" stranded >/dev/null || fail stranded
echo reused >"$T/birth"
cmd_fleet show "$n" --json | jq -e '.main.state=="gone"' >/dev/null || fail 'pid reuse'
got="$(cmd_fleet sent)"; grep -q 'not delivered.*stranded' <<<"$got" || fail 'stranded message'
[ -s "$T/live" ] || fail 'killed replacement'
: >"$T/live"; rm "$T/busy"
open || fail reopen
[ "$id" != "$(cat "$T/live")" ] && ! grep -q stranded "$T/history" || fail 'old target inherited'
cmd_fleet stop "$n" || fail stop
[ ! -s "$T/live" ] && grep -q /exit "$T/keys" || fail 'graceful exit'
pass 'scoped adoption, split-pane refusal, pid reuse, queued retirement, reopen and graceful stop'

: >"$T/keys"; : >"$T/menu"
got="$(open)"; grep -q 'brief is waiting' <<<"$got" || fail 'startup question'
[ -s "$T/live" ] && [ ! -s "$T/keys" ] || fail 'a startup question killed the session or got keys'
rm "$T/menu"; _main_locked tick && grep -q 'Take over.' "$T/history" || fail 'brief after the question'
pass 'a startup question keeps the session and the brief waits for it'

: >"$T/blocked"; cmd_fleet show "$n" --json | jq -e '.main.state=="open"' >/dev/null || fail 'blocked tmux read as gone'
rm "$T/blocked"
mkdir -p "$OSRC_HOME/sendq/.fleet/broken"; echo '{half' >"$OSRC_HOME/sendq/.fleet/broken/1.msg"
jq -cn '{event:"start",session_id:"main-bad",ts:"2026-01-01T00:00:00Z",main:{name:"Bad",state:"open"}}' >>"$OSRC_SESSION_REGISTRY"
got="$(cmd_fleet tell "$n" 'after damage' 2>/dev/null)"; grep -q landed <<<"$got" || fail 'one damaged record blocked the others'
got="$(cmd_fleet sent "$n" 2>/dev/null)"; grep -q 'after damage' <<<"$got" || fail 'damaged history'
mkdir -p "$OSRC_SESSIONS"
(_main_locked() { return 1; }; cmd_fleet ls --json >/dev/null) || fail 'fleet ls failed while another operation ran'
cmd_fleet stop "$n" >/dev/null 2>&1 || fail 'stop after damage'
pass 'a blocked tmux, a damaged record and a busy lock do not lose or block other sessions'

: >"$T/drop"
if open; then fail 'unconfirmed brief'; fi
[ ! -s "$T/live" ] && jq -se 'last.main.state=="failed"' "$OSRC_SESSION_REGISTRY" >/dev/null || fail 'failed launch cleanup'
echo '[{"pid":123,"session_id":"peer","task_summary":"Outside","alive":true}]' >"$T/peer"
refuse tell Outside hello
grep -q 'fleet open' "$T/out" || fail 'outside tmux guidance'
refuse stop Outside
refuse adopt Outside
OSRC_PLATFORM=windows refuse open Windows --dir "$T" task
grep -q winpty "$T/out" || fail 'Windows guidance'
pass 'failed opening, unreachable peer, ownership boundary and Windows'

rm "$T/drop"
echo independent >"$T/live"
echo '[{"pid":123,"session_id":"outside-1","task_summary":"Outside","alive":true,"pid_start":"reused","cwd":"project"}]' >"$T/peer"
ps() {
  case "$*" in *tpgid*) printf '123 123 s001 claude\n' ;; *) return 1 ;; esac
}
_fleet_cc_session_for_pane() { printf 'outside-1\t123\n'; }
got="$(cmd_fleet tell Outside 'read this')"; grep -q landed <<<"$got" || fail 'proved independent pane'
_fleet_cc_session_for_pane() { printf 'another-session\t123\n'; }
refuse tell Outside 'wrong session'
refuse stop Outside
pass 'independent foreground peer requires matching pane ancestry and identity'
