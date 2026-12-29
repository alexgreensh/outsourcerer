# The heartbeat never starts a worker. No queue means no Python startup.
_survival() {
  python3 -I -B "${_OSRC_FACTORY_DIR:-$SCRIPT_DIR}/lib/survival.py" "$OSRC_HOME" "$@"
}

_survival_tick() {
  [ -f "$OSRC_HOME/land/survival.sqlite" ] || return 0
  _survival tick
}

_survival_landed() {
  local receipt="$1" intent="$2"
  shift 2
  printf '[%s,%s]\n' "$receipt" "${intent:-null}" | _survival land "$@" >/dev/null ||
    echo "land: branch moved, but outcomes could not schedule its checks" >&2
}

_survival_export() {
  if [ -n "${1:-}" ]; then
    local repo
    repo="$(jq -r '.repo // empty' "$OSRC_HOME/hub/projects/$1.json" 2>/dev/null)"
    [ -n "$repo" ] && [ -d "$repo" ] || { echo null; return; }
    set -- --repo "$repo"
  else
    set --
  fi
  if [ -f "$OSRC_HOME/land/survival.sqlite" ]; then _survival export "$@" || echo null
  else echo '{"by":"model","groups":[]}'; fi
}

# Compare only fresh readings from the same weekly window. A flat meter may just
# mean the provider hasn't published this job yet.
_survival_meter() {
  local window
  case "$1" in cc) window=claude7d ;; cx) window=codexwk ;; *) return 0 ;; esac
  _osrc_meter_windows 2>/dev/null | awk -v w="$window" '
    $1==w && $3~/^[0-9]+$/ && ($4=="-" || ($4~/^[0-9]+$/ && $4<=600)) { print $2, $3 }'
}

_survival_usage() {
  local after=""
  [ -z "$2" ] || after="$(_survival_meter "$1")"
  jq -cn --arg a "$2" --arg b "$after" --arg start "$3" --arg stop "$(date +%s)" '
    ($a|split(" ")) as $before | ($b|split(" ")) as $after |
    if ($start|tonumber) > ($stop|tonumber) then {} else
    {started_epoch:($start|tonumber),wall_seconds:(($stop|tonumber)-($start|tonumber))}
    + (if ($before|length)==2 and $before[1]==$after[1] and ($after[0]|tonumber)>($before[0]|tonumber)
       then {weekly_pct:(($after[0]|tonumber)-($before[0]|tonumber))} else {} end) end'
}
