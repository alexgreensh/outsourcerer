#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# test_jq_text.sh: lib/jq-text.sh gives the text and exit status `jq | tr -d '\r'` gives, without the
# second process where it cannot matter; and a plan's task list is read with one jq, not one per task.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; SRC="$HERE/../outsourcerer.sh"
command -v jq >/dev/null 2>&1 || { echo "SKIP: jq not installed"; exit 0; }
TMP="$(mktemp -d "${TMPDIR%/}/.test-jq-text.XXXXXX")" || { echo "FAIL: cannot create scratch directory"; exit 1; }
trap 'rm -rf "$TMP"' EXIT
export HOME="$TMP/home" OSRC_HOME="$TMP/state" OSRC_HEARTBEAT_DISABLED=1; mkdir -p "$HOME" "$OSRC_HOME"
pass=0; fail=0
ok() { echo "PASS: $1"; pass=$((pass + 1)); }
bad() { echo "FAIL: $1"; fail=$((fail + 1)); }
OSRC_SOURCED=1 . "$SRC" >/dev/null 2>&1
type _task_list >/dev/null 2>&1 || . "$HERE/../factory-tasks.sh"

# Real programs behind logging wrappers, so the processes one call starts can be counted.
JQ="$(command -v jq)"; TR="$(command -v tr)"; mkdir "$TMP/bin"
printf '#!/bin/sh\necho jq >> "%s/calls"\nexec "%s" "$@"\n' "$TMP" "$JQ" > "$TMP/bin/jq"
printf '#!/bin/sh\necho tr >> "%s/calls"\nexec "%s" "$@"\n' "$TMP" "$TR" > "$TMP/bin/tr"
chmod +x "$TMP/bin/jq" "$TMP/bin/tr"
OLDPATH="$PATH"; PATH="$TMP/bin:$PATH"; hash -r
count() { grep -c "^$1\$" "$TMP/calls" 2>/dev/null; }

DOC='{"id":"t1","s":"a\r\nb","n":null,"list":[1,2]}'
old() { jq "$@" | tr -d '\r'; return "${PIPESTATUS[0]}"; }
same() {   # <label> <jq args...>: the same bytes and status as the filtered call
  local label="$1" a b ra rb; shift
  a="$(printf '%s' "$DOC" | old "$@" 2>/dev/null; echo "rc$?")"; b="$(printf '%s' "$DOC" | _osrc_jq_text "$@" 2>/dev/null; echo "rc$?")"
  [ "$a" = "$b" ] && ok "same text and status: $label" || bad "$label: [$b] instead of [$a]"
}
same "JSON output with a carriage return in a string" -c .
same "raw output drops it" -r .s
same "raw output, clustered flag" -cr .s
same "raw output, long flag" --raw-output .s
same "joined output" -j .s
same "-e on null keeps status 1" -e .n
same "a broken filter keeps jq's status" -c '.['
same "an error raised by the filter" -ce 'error("x")'
same "arguments that look like flags" -c --arg v "-r" '.id + $v'

case "${OSTYPE:-}" in
  msys*|cygwin*|win32*) echo "INFO: Windows filters every call; the process count is checked elsewhere" ;;
  *) : > "$TMP/calls"; printf '%s' "$DOC" | _osrc_jq_text -c . >/dev/null
     [ "$(count jq)" = 1 ] && [ "$(count tr)" = 0 ] && ok "JSON output starts jq alone" || bad "JSON output started: $(tr '\n' ' ' < "$TMP/calls")" ;;
esac
( OSTYPE=msys; : > "$TMP/calls"; printf '%s' "$DOC" | _osrc_jq_text -c . >/dev/null; [ "$(count tr)" = 1 ] ) \
  && ok "Windows filters JSON output too" || bad "Windows output is not filtered"
out="$( jq() { "$JQ" "$@" | sed 's/$/\r/'; }; printf '%s' "$DOC" | _osrc_jq_text -c .list )"
[ "$out" = "[1,2]" ] && ok "a jq that writes CRLF is filtered" || bad "CRLF output kept: $(printf '%s' "$out" | od -c | head -2)"
( jq() { return 7; }; _osrc_jq_text -r . >/dev/null ); rc=$?
[ "$rc" = 7 ] && ok "a failing jq keeps its status through the filter" || bad "status became $rc"

# ---- the task list
D="$OSRC_HOME/plans/p/tasks"; mkdir -p "$D"
[ "$(_task_list p)" = "[]" ] && ok "a plan with no tasks lists []" || bad "empty plan: $(_task_list p)"
for i in 1 2 3 9 10 11; do printf '{"id":"t%s","state":"todo"}' "$i" > "$D/t$i.json"; done   # no final newline
: > "$TMP/calls"; out="$(_task_list p 2>"$TMP/err")"
n="$(count jq)"
[ "$n" = 1 ] && ok "six task files are read with one jq" || bad "six task files took $n jq processes"
[ "$(jq -r 'map(.id) | join(",")' <<<"$out")" = "t1,t2,t3,t9,t10,t11" ] && [ ! -s "$TMP/err" ] && ok "in number order, no warning" || bad "order: $out $(cat "$TMP/err")"
damaged() {   # <label> <file text>: t2 is skipped with a warning, every other task stays
  printf '%s' "$2" > "$D/t2.json"
  out="$(_task_list p 2>"$TMP/err")"
  [ "$(jq -r 'map(.id) | join(",")' <<<"$out")" = "t1,t3,t9,t10,t11" ] && [ "$(grep -c 'skipping damaged task file .*/t2.json' "$TMP/err")" = 1 ] \
    && ok "damaged file ($1) is skipped by name, the rest stay" || bad "damaged ($1): $out $(cat "$TMP/err")"
}
damaged "cut short" '{"id":"t2","state":'
damaged "empty" ''
damaged "not an object" '[]'
damaged "no id" '{"state":"todo"}'
rm -f "$D/t2.json"; ln -s "$TMP/nowhere" "$D/t0.json"
[ "$(_task_list p 2>/dev/null | jq length)" = 5 ] && ok "a dangling link hides no task" || bad "dangling link: $(_task_list p 2>&1)"
PATH="$OLDPATH"

echo "RESULT: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
