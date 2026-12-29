# Only doctor goes over the wire during planning. Discard all free text and
# key the short cache by target so re-registering a name cannot inherit room.
_machine_room_probe() (
  local target="$1" cache="$2" answer tmp
  umask 077
  answer="$(_machine_probe "$target" probe | jq -ce '
    {room,gaps:(if .gaps==[] then [] else [1] end),
     load:(.load | if type=="object" then
       {idle_cores,available_mb,memory_pressure,disk_kb,floor_kb,promised_cores,
        queue,quiet_s,busy,exclusive,usable_cores,usable_mb,lane_mb,pending}
       | with_entries(select(.value|type=="number")) else {} end)}')" || answer=null
  tmp="$(mktemp "$cache.new.XXXXXX")" || return 1
  jq -cn --argjson answer "$answer" '{time:now,answer:$answer}' > "$tmp" &&
    mv -f "$tmp" "$cache" || { rm -f "$tmp"; return 1; }
)

_machine_cached() {
  jq -c 'select(now >= .time and now-.time < 5) | .answer' "$1" 2>/dev/null
}

_machine_probes() (
  local dir="$OSRC_HOME/machines/room" f name target key cache answer
  local -a names=() files=()
  umask 077
  [ ! -L "$dir" ] && mkdir -p "$dir" || return 1
  for f in "$OSRC_HOME"/machines/hosts/*; do
    [ -f "$f" ] || continue
    name="${f##*/}"
    target="$(_machine_target "$name")" || continue
    key="$(printf '%s' "$target" | _machine_hash)" || continue
    cache="$dir/$key"
    if [ -z "$(_machine_cached "$cache")" ]; then
      _machine_room_probe "$target" "$cache" </dev/null >/dev/null 2>&1 &
    fi
    names+=("$name"); files+=("$cache")
  done
  wait
  for key in "${!names[@]}"; do
    answer="$(_machine_cached "${files[key]}")"
    printf '%s\t%s\n' "${names[key]}" "${answer:-null}"
  done
)

_osrc_checkout_ready() {
  local dirty
  sha="$(git rev-parse --verify HEAD)" && repo="$(git config --get remote.origin.url)" &&
    dirty="$(git status --porcelain=v1 --untracked-files=all --ignore-submodules=none)" &&
    [ -z "$dirty" ] && [ "$(git rev-list --count "$sha" --not --remotes=origin)" = 0 ] &&
    jq -cn --arg repo "$repo" --arg base "$sha" \
      '{repo:$repo,base:$base,brief:"check"}' | _machine_valid_job
}

_machine_pick() {
  local here why repo sha
  here="$(_mhost_doctor probe here)" || here=null
  why="$(_osrc_load_py places check '' '' '' <<< "$here")" || return 1
  [ -n "$why" ] || return 0
  _osrc_checkout_ready 2>/dev/null || return 0
  { printf '%s\n' "$here"; _machine_probes; } | _osrc_load_py places auto '' '' ''
}

# Only an explicit local choice clears cmd_bg's destination. An error, lost
# offer or unrecognized reply must never fall through into a second launch.
_machine_route() {
  local name="$_bg_on"
  if [ "$name" = auto ]; then
    _osrc_has_machines || die "machine: no registered worker has room, check machine doctor NAME"
    name="$(_machine_pick)" || return 1
    _bg_plan_here=1
    if [ -z "$name" ]; then _bg_on=""; return 0; fi
  fi
  _machine_bg "$name" "$@"
}

# The job already owns a place in the slot queue. Sample outside its lock,
# without counting our own ticket. Unknown readings retain the normal gate.
_osrc_place_slot() {
  local load why
  [ "${OSRC_JOBS_FORCE:-0}" != 1 ] || return 0
  load="$(_osrc_load_room)" || return 0
  why="$(jq -cn --argjson load "$load" --arg lane "${OSRC_FACTORY_LANE_MB:-768}" \
    '{room:1,gaps:[],load:($load+{lane_mb:($lane|tonumber),pending:0})}' |
    _osrc_load_py places check '' '' '')" || return 0
  case "$why" in ''|unknown*) return 0 ;; esac
  _OSRC_SLOTS_PRESSURE="$why"; _OSRC_SLOTS_BUSY=0
  return 1
}

# Preview only. Never consume a spend marker, ask for a grant, fetch or launch.
_osrc_place_cloud() (
  local vehicle lane file
  [ "${OSRC_HEAVY_LOCAL:-0}" != 1 ] && _cloudrun_consent_ok && _osrc_spend_libs_ok || return 1
  [[ "$base" =~ ^[a-zA-Z0-9_][a-zA-Z0-9._/-]*$ ]] || return 1
  [ "$(git rev-parse --verify "refs/remotes/origin/$base")" = "$sha" ] || return 1
  for file in "$OSRC_HOME/remote/$id.json" "$OSRC_HOME/cloud/$id.orphan" "$OSRC_HOME/cloud/$id.brief.md"; do
    [ ! -e "$file" ] && [ ! -L "$file" ] || return 1
  done
  _cloudrun_repo_match "$repo" "$PWD" && _cloudrun_private_text "$repo $base $check" || return 1
  vehicle="$(_cloudrun_pick_vehicle auto "${OSRC_CODEX_CLOUD_ENV:-}")" || return 1
  case "$vehicle" in claude) lane=cc ;; codex) lane=cx ;; *) return 1 ;; esac
  case "$(osrc_lane_billing "$lane" "" "$vehicle")" in
    subscription|free) printf '%s' "$vehicle" ;;
    *) return 1 ;;
  esac
)

_osrc_compare_places() (
  local mode="$1" preview="$2" repo sha move="" check prefix base id cloud="" result pick name brief
  local self="${SCRIPT_PATH:-outsourcerer}" WITH_SPEC=""
  shift 2
  printf -v check '%q ' "$@"
  check="${check% }"
  if ! _osrc_checkout_ready 2>/dev/null; then
    move="needs a clean committed checkout available from origin"
  elif [ "$(osrc_where Run "$*" | head -1)" != cloud ]; then
    move="needs this computer"
  else
    prefix="$(git rev-parse --show-prefix)" || return 1
    if [ -n "$prefix" ]; then printf -v check 'cd -- %q && %s' "$prefix" "$check"; fi
    if ! ( _secret_scan "$repo $check $*" cloudrun hosted && [ "${OSRC_SECRET_HIT_COUNT:-0}" = 0 ] ) >/dev/null 2>&1; then
      move="cannot verify safe sharing"
    else
      base="$(git symbolic-ref --quiet --short HEAD)" || base=""
      id="$(_osrc_heavy_lane_id "$check" "$sha")"
      cloud="$(_osrc_place_cloud 2>/dev/null)" || cloud=""
    fi
  fi
  [ -z "$move" ] || [ "$mode" = where ] || return 0
  result="$({ printf '%s\n' "$preview"; _machine_probes; } |
    _osrc_load_py places "$mode" "$spec" "$move" "$cloud")" || return 1
  if [ "$mode" = where ]; then printf '%s\n' "$result"; return 0; fi
  read -r pick name <<< "$result"
  case "$pick" in
    on)
      printf 'heavy: %s has room. Cancel this wait before asking an agent: %q bg --on %q run -- %q\n' \
        "$name" "$self" "$name" "Run this check from the repository root and report the result: $check" ;;
    cloud)
      brief="$(_osrc_heavy_brief "$id" "$check" "$repo" "$base" "$sha")" || return 1
      printf 'heavy: cloud is available. Cancel this wait before approving: %q cloud start %q --repo %q --base %q --brief %q --vehicle %q --sha %q\n' \
        "$self" "$id" "$repo" "$base" "$brief" "$cloud" "$sha" ;;
  esac
)

_osrc_place_hint() { _osrc_compare_places hint '{"fits":false}' "$@"; }
