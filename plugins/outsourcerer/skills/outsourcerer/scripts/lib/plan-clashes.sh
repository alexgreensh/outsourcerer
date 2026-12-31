# Read the same finished task snapshot as status or supervise. Never dispatch or land.
_plan_clashes() {
  python3 -I "$_OSRC_FACTORY_DIR/lib/plan_clashes.py" "$1" <<<"$2" 2>/dev/null || printf '[]'
}

_plan_clash_lines() {
  _osrc_jq_text -r --arg mode "$1" '.[] |
    (if $mode=="event" then ((.commits+.tasks | join("-"))+"\t") else "" end)
    + "Merge clash: \(.tasks[0]) (\(.commits[0])) and \(.tasks[1]) (\(.commits[1])) in "
    + (.files | map(@json) | join(", "))'
}

# _sv_observe_emit holds the plan lock. Status may warm the cache but never consumes an alert.
_plan_clash_events() {
  local plan="$1" pd="$2" key detail sent prior
  while IFS="$(printf '\t')" read -r key detail; do
    [ -n "$key" ] || continue
    sent="$pd/clashes/$key.sent"
    [ ! -e "$sent" ] || continue
    # A delivery recorded with the base commit as a prefix counts too.
    for prior in "$pd/clashes/"*-"$key.sent"; do [ ! -e "$prior" ] || continue 2; done
    _sv_append clash "plan.$plan" "$detail" "$(_osrc_q "$SCRIPT_PATH") plan status $(_osrc_q "$plan")" "$4" "$5" "clash-$plan-$key" &&
      : > "$sent"
  done <<EOF_CLASHES
$(_plan_clashes "$pd" "$3" | _plan_clash_lines event)
EOF_CLASHES
  return 0
}
