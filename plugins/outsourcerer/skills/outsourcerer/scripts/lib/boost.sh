#!/usr/bin/env bash
# boost.sh -- `boost`: expert words for a prompt, picked for this prompt, plus the rules for using them.
# It calls no model and rewrites nothing: the agent that reads it does the rewrite, with the user's own words
# and project in view. Words live in lib/boost-words.txt. Method: references/prompt-boost.md.

_OSRC_BOOST_WORDS="${_OSRC_BOOST_WORDS:-$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)/boost-words.txt}"

# _boost_pick <max> <fields-csv> : prompt on stdin -> "field|term|meaning|ask" lines, best first.
# tr makes the prompt one line of lowercase words first: awk joining 80,000 lines itself took 50 seconds.
# A trigger counts at the start of a word ("animat" finds "animation"); up to 3 letters, only as a whole word ("ci", not "city"). A word needs a trigger of its own, or its field
# asked for by name; ties keep the file's order, and one field gives at most three words, so a UI prompt still
# hears about tests.
_boost_pick() {
  { LC_ALL=C tr -cs 'a-zA-Z0-9' ' ' | LC_ALL=C tr 'A-Z' 'a-z'; echo; } | LC_ALL=C awk -F '|' -v max="$1" -v want="$2" '
    FNR == NR { t = " " $0 " "; want = "," want ","; next }
    /^#/ || NF < 5 { next }
    { named = index(want, "," $1 ","); if (want != ",," && !named) next
      if ($1 == "game" && !named && t !~ / (game|platformer|player)/) next   # "make the button jump out" is no game
      s = named ? 1 : 0; k = split($5, g, ","); for (i = 1; i <= k; i++) if (index(t, " " g[i] (length(g[i]) > 3 ? "" : " "))) s += 2
      if (s) { n++; sc[n] = s; f[n] = $1; row[n] = $1 "|" $2 "|" $3 "|" $4 } }
    END { cap = (want == ",,") ? 3 : max
      for (c = 0; c < max; c++) { b = 0
        for (i = 1; i <= n; i++) if (!used[i] && per[f[i]] < cap && (!b || sc[i] > sc[b])) b = i
        if (!b) break; used[b] = 1; per[f[b]]++; print row[b] } }' /dev/stdin "$_OSRC_BOOST_WORDS"
}

cmd_boost() {
  local max=8 fields="" json=0 text="" a picks
  [ -r "$_OSRC_BOOST_WORDS" ] || die "boost: the word list is missing ($_OSRC_BOOST_WORDS); reinstall the plugin"
  while [ $# -gt 0 ]; do a="$1"; shift
    case "$a" in
      --max) max="${1:-}"; [ $# -gt 0 ] && shift; case "$max" in *[!0-9]*) false ;; *[1-9]*) ;; *) false ;; esac || die "boost: --max needs a number above 0" ;;
      --field|--fields) fields="$(printf '%s' "${1:-}" | LC_ALL=C tr 'A-Z' 'a-z' | tr -d '[:space:]')"; [ $# -gt 0 ] && shift   # "UI, testing"
        case "$fields" in *[!a-z0-9,_-]*) false ;; *[a-z]*) ;; *) false ;; esac || die "boost: --field needs a name (see: boost --list)" ;;
      --json) json=1 ;;
      -h|--help) printf '%s\n' 'boost: expert words that fit a prompt, plus the rules for rewriting it. Runs locally, calls no model.' \
          '  boost "make the dashboard look better"   boost - < brief.md   (use the file form for text you did not write)' \
          '  --field ui,testing  only these fields    --max N  how many words    --json    --list  every word by field'; return 0 ;;
      --list) awk -F '|' '!/^#/ && NF >= 5 { if (!($1 in s)) o[++n] = $1; s[$1] = s[$1] (s[$1] == "" ? "" : ", ") $2 } END { for (i = 1; i <= n; i++) print o[i] ": " s[o[i]] }' "$_OSRC_BOOST_WORDS"; return 0 ;;
      -) text="$(cat)" ;;
      --) text="$text${text:+ }$*"; break ;;
      -[[:space:]]*) text="$text${text:+ }$a" ;;   # a prompt that opens with a list
      -*) die "boost: unknown flag '$a' (use --field, --max, --json, --list, or - to read stdin)" ;;
      *) text="$text${text:+ }$a" ;;
    esac
  done
  case "$text" in *[![:space:]]*) ;; *) die "boost: give the prompt, e.g. boost \"make the dashboard look better\", or pipe it: boost - < brief.md" ;; esac
  for a in $(printf '%s' "$fields" | tr ',' ' '); do
    awk -F '|' -v f="$a" '$1 == f { ok = 1 } END { exit !ok }' "$_OSRC_BOOST_WORDS" || die "boost: no field '$a' (fields: $(awk -F '|' '!/^#/ && NF >= 5 && !s[$1]++ { printf "%s%s", (n++ ? ", " : ""), $1 }' "$_OSRC_BOOST_WORDS"))"
  done
  picks="$(printf '%s\n' "$text" | _boost_pick "$max" "$fields")"
  if [ "$json" = 1 ]; then
    have jq || die "boost: --json needs jq"
    printf '%s' "$picks" | jq -Rnc '[inputs | split("|") | {field:.[0], term:.[1], meaning:.[2], ask:.[3]}]'; return
  fi
  if [ -n "$picks" ]; then
    echo "WORDS that may fit this prompt:"
    printf '%s\n' "$picks" | awk -F '|' '{ printf "- %s: %s. Ask: %s\n", $2, $3, $4 }'
  else
    echo "WORDS: none in the list fit this prompt. Use the field's own terms, or name one: boost --field <$(awk -F '|' '!/^#/ && NF >= 5 && !s[$1]++ { printf "%s%s", (n++ ? "|" : ""), $1 }' "$_OSRC_BOOST_WORDS")>"
  fi
  cat <<'EOF'

REWRITE the prompt yourself, deeper and not bigger:
1. Keep every request, limit and name the user gave. Add no feature, spend or deadline.
2. Use 2 to 5 of the words, only where one changes what gets built. Write the ask, not just the word. Skip the rest.
3. Name the raw material to start from (files, logs, the running page), not a summary of it.
4. Say what, other than the author, shows it worked: a test, a measurement, a second source.
5. Let an experiment settle what one can. List taste and product choices as the user's, with your pick.
Show the user the new prompt with one line on what you added, then start. Wait only if it changes what they asked for.
EOF
}
