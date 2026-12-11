#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# test_naming_aliases.sh — every friendly alias (lib/naming.sh) reaches the SAME handler, with the
# same arguments, as the name it stands for; old names keep working; --help teaches the new names.
# Layer 1 drives the real main() with only the leaf handlers stubbed (the dispatch is what is
# proven). Layer 2 runs the real script end to end in a scratch state home. OFFLINE.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SRC="$SCRIPT_DIR/../outsourcerer.sh"
LIB="$SCRIPT_DIR/../lib/naming.sh"
[ -f "$SRC" ] && [ -f "$LIB" ] || { echo "FAIL: cannot find $SRC or $LIB"; exit 1; }

T="${TMPDIR%/}/osrc-naming-test-$$"
export OSRC_HOME="$T/home" HOME="$T/fakehome"
mkdir -p "$OSRC_HOME" "$HOME"
trap 'rm -rf "$T"' EXIT
unset OSRC_PROVIDER OUTSOURCERER_PROVIDER CLAUDE_CODE_SESSION_ID

pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

# ---- layer 1: real main(), leaf handlers stubbed to report who was called with what ----
# Each call runs in its own subshell so a stub or an exit never leaks into the next case.
# Source ONCE (an 18k-line script is slow on a loaded box); each case forks a subshell of it.
OSRC_SOURCED=1 . "$SRC" >/dev/null 2>&1
set -uo pipefail; trap 'rm -rf "$T"' EXIT
dispatch() {
  ( for f in cmd_brief cmd_tab second_opinion cmd_watcher parity parity_codex parity_droid parity_cursor parity_hermes cmd_supervise cmd_mode; do
      eval "$f() { echo \"HANDLER $f\${*:+ \$*}\"; }"
    done
    osrc_hub_beat_cmd() { :; }; _warn_unwatched() { :; }; _blind_turn_guard() { :; }; _state_home_preflight() { :; }
    main "$@" ) 2>&1
}

# alias argv | original argv | the handler line both must produce
CASES='checkin|brief|HANDLER cmd_brief
advisors what is 2+2|second-opinion what is 2+2|HANDLER second_opinion what is 2+2
spend|tab|HANDLER cmd_tab
spend --json|tab --json|HANDLER cmd_tab --json
supervise --install|watcher install|HANDLER cmd_watcher install
supervise --uninstall|watcher uninstall|HANDLER cmd_watcher uninstall
connect codex|parity-codex|HANDLER parity_codex
connect droid|parity-droid|HANDLER parity_droid
connect cursor|parity-cursor|HANDLER parity_cursor
connect hermes|parity-hermes|HANDLER parity_hermes
connect devin|parity|HANDLER parity
mode autopilot|mode autopilot|HANDLER cmd_mode autopilot'
tested=""
while IFS='|' read -r a o want; do
  # shellcheck disable=SC2086  # word-split the argv on purpose
  got_a="$(dispatch $a)"; got_o="$(dispatch $o)"
  if [ "$got_a" = "$want" ] && [ "$got_o" = "$want" ]; then ok "'$a' and '$o' both reach: $want"
  else bad "'$a' -> [$got_a], '$o' -> [$got_o], want [$want]"; fi
  tested="$tested ${a%% *}"
done <<EOF
$CASES
EOF

# Negative control: with the resolver gone, an alias must NOT reach the handler (the check can fail).
got="$( ( unset -f _osrc_name_resolve; dispatch checkin ) )"
case "$got" in *"unknown subcommand 'checkin'"*) ok "control: without lib/naming.sh, checkin is unknown" ;; *) bad "control: checkin dispatched without the resolver: [$got]" ;; esac
# Plain supervise (no --install) must still reach cmd_supervise untouched, args intact.
got="$(dispatch supervise --once abc)"
[ "$got" = "HANDLER cmd_supervise --once abc" ] && ok "plain supervise is not rewritten" || bad "supervise rewritten: [$got]"
# Global flags before an alias still work (resolution runs after them).
got="$(dispatch --cap weekly\<=40 spend)"
[ "$got" = "HANDLER cmd_tab" ] && ok "global flag before an alias still dispatches" || bad "global flag + alias: [$got]"
got="$(dispatch supervise --install extra)"; case "$got" in *"takes no other arguments"*) ok "supervise --install refuses stray args" ;; *) bad "supervise --install extra: [$got]" ;; esac

# Coverage: every top-level alias arm in _osrc_name_resolve is exercised above.
arms="$(awk '/^_osrc_name_resolve\(\)/{f=1} f&&/^}/{exit} f' "$LIB" | sed -n 's/^    \([a-z-]*\))[ ].*/\1/p; s/^    \([a-z-]*\))$/\1/p')"
[ -n "$arms" ] || bad "could not read the alias arms from $LIB"
for a in $arms; do
  case " $tested " in *" $a "*) ok "alias arm '$a' is covered" ;; *) bad "alias arm '$a' has no dispatch case in this test" ;; esac
done

# ---- layer 2: the real script, end to end ----
run() { bash "$SRC" "$@" 2>&1; }
rmain() { ( main "$@" ) 2>&1; }   # the real main() and handlers, forked from the one sourced copy
out="$(run mode autopilot)"; [ "$(cat "$OSRC_HOME/mode" 2>/dev/null)" = auto ] && ok "mode autopilot stores auto (old file format kept)" || bad "mode autopilot: [$out] file=[$(cat "$OSRC_HOME/mode" 2>/dev/null)]"
out="$(rmain mode ask-first)"; [ "$(cat "$OSRC_HOME/mode" 2>/dev/null)" = manual ] && ok "mode ask-first stores manual" || bad "mode ask-first: [$out]"
case "$out" in *"ask-first —"*) ok "mode output speaks the new name" ;; *) bad "mode ask-first output: [$out]" ;; esac
rmain mode reset >/dev/null; rmain mode manual >/dev/null; [ "$(cat "$OSRC_HOME/mode")" = manual ] && ok "old name 'manual' still accepted" || bad "manual refused"
rmain mode reset >/dev/null; rmain mode B >/dev/null; [ "$(cat "$OSRC_HOME/mode")" = manual ] && ok "old letter 'B' still accepted" || bad "B refused"
rmain mode reset >/dev/null; rmain mode auto >/dev/null; [ "$(cat "$OSRC_HOME/mode")" = auto ] && ok "old name 'auto' still accepted" || bad "auto refused"
rmain mode reset >/dev/null; out="$(rmain mode)"
case "$out" in *"autopilot|ask-first|hybrid"*) ok "mode menu teaches autopilot|ask-first|hybrid" ;; *) bad "mode menu: [$out]" ;; esac

a="$(run spend)"; o="$(run tab)"
[ "$a" = "$o" ] && ok "spend and tab print the same output end to end" || bad "spend vs tab differ"

out="$(run connect)"; rc=$?
[ "$rc" = 0 ] && case "$out" in *"hosts: codex droid cursor hermes devin"*) true ;; *) false ;; esac && ok "connect (no host) prints usage, exit 0" || bad "connect: rc=$rc [$out]"
out="$(run connect nowhere)"; rc=$?
[ "$rc" != 0 ] && case "$out" in *"unknown host 'nowhere'"*) true ;; *) false ;; esac && ok "connect <unknown> refuses, names the hosts" || bad "connect nowhere: rc=$rc [$out]"

help="$(run --help)"
tail_help="$(printf '%s\n' "$help" | sed -n '/^Names to hold/,$p')"
miss=""; for want in "supervise --install" "mode autopilot | ask-first | hybrid" "checkin" "advisors" "also \`spend\`" "connect codex|droid|cursor|hermes|devin"; do
  case "$tail_help" in *"$want"*) ;; *) miss="$miss [$want]" ;; esac; done
[ -n "$tail_help" ] && [ -z "$miss" ] && ok "--help ends with the alias names" || bad "--help alias block missing:${miss:- the whole block}"
first="$(printf '%s\n' "$help" | head -1)"
case "$first" in *"Devin CLI models (default GLM-5.2)"*) bad "--help first line still says Devin-only" ;; *) ok "--help first line describes the tool today" ;; esac
out="$(run no-such-verb)"; case "$out" in *checkin*spend*advisors*connect*) ok "unknown-verb hint lists the new names" ;; *) bad "hint: [$(printf '%s' "$out" | tail -1 | cut -c1-200)]" ;; esac

echo "naming aliases: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
