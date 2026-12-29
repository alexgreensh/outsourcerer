# Run "machine worker" in the user's desktop session. SSH only drops mail
# and reconciles existing jobs. It never launches a provider or clones a repo.
_mhost_checkout() { printf '%s/machine-host/checkouts/%s' "$OSRC_HOME" "$1"; }
_mhost_active() { python3 -I "$_OSRC_FACTORY_DIR/lib/machine_io.py" active "$OSRC_HOME/machine-host/jobs"; }

_mhost_doctor() {
  local root="$OSRC_HOME/machine-host" room=0 cap age tool f queued=0 gaps="" _OSRC_SLOTS_N=0
  local load lane="${OSRC_FACTORY_LANE_MB:-768}" pending=0 active
  for tool in git python3; do
    command -v "$tool" >/dev/null || gaps="$gaps
fixable install $tool on the worker"
  done
  [ ! -d "$OSRC_HOME" ] || [ -w "$OSRC_HOME" ] || gaps="$gaps
needs-you make the worker state folder writable"
  if [ "${2:-}" = here ]; then
    age=0; cap="$(_osrc_slots_max)" || return 1
  else
    age="$(jq -er 'now-.time|floor' "$root/worker.json" 2>/dev/null)" || age=""
  fi
  if [ -z "$age" ] || [ "$age" -gt 45 ]; then
    gaps="$gaps
needs-you sign in and run machine worker in Terminal"
  else
    [ "${2:-}" = here ] || cap="$(jq -er '.cap' "$root/worker.json")" || return 1
    [[ "$cap" =~ ^[0-9]{1,8}$ ]] || return 1
    [ "$cap" != 0 ] || cap=100000
    _osrc_slots_count --preview "$OSRC_HOME"/job-slots/run.* "$OSRC_HOME"/job-slots/wait.* >/dev/null
    active="$(_mhost_active)" || return 1
    while read -r _ f; do
      [ -n "$f" ] || continue
      [ -f "$OSRC_HOME/job-slots/run.$f" ] || _osrc_slots_queued "$f" || queued=$((queued+1))
      [ -f "$OSRC_HOME/job-slots/run.$f" ] || pending=$((pending+1))
    done <<< "$active"
    room=$((cap - _OSRC_SLOTS_N - queued))
    if [ "$room" -le 0 ]; then room=0; gaps="$gaps
fixable wait for a free job slot"; fi
  fi
  _osrc_admit_number "$lane" || lane=768
  load="$(_osrc_load_room)" || load='{}'
  jq -cn --arg id "$1" --argjson room "$room" --arg gaps "$gaps" --argjson load "$load" \
    --argjson lane "$lane" --argjson pending "$pending" \
    '{v:1,id:$id,room:$room,gaps:($gaps|split("\n")|map(select(length>0))),
      load:($load + {lane_mb:$lane,pending:$pending})}'
}

_mhost_bundle() {
  local f base
  f="$(_mhost_file "$1")"
  base="$(jq -er 'select(.state=="done")|.job.base' "$f")" || return 1
  git -C "$(_mhost_checkout "$1")" bundle create - "refs/heads/machine/$1" "^$base"
}

_mhost_pin() {
  jq -e --arg p "$PROVIDER" --arg d "$_OSRC_PIN_DISP" --arg m "$_OSRC_PIN_MODEL" \
    '.state=="running" and .job.route=={provider:$p,disp:$d,model:$m}' "$(_mhost_file "$1")" >/dev/null
}

_mhost_launch() (
  local _mhost_claim="$1" f repo base dest provider model verb brief
  f="$(_mhost_file "$1")"; dest="$(_mhost_checkout "$1")"
  jq -ce '.job | select(has("route"))' "$f" | _machine_valid_job || exit 1
  repo="$(jq -er .job.repo "$f")" && base="$(jq -er .job.base "$f")" || exit 1
  provider="$(jq -er .job.route.provider "$f")" && model="$(jq -er .job.route.model "$f")" || exit 1
  verb="$(jq -er .job.verb "$f")" && brief="$(jq -j '.job.brief+"."' "$f")" || exit 1
  brief="${brief%.}"
  [ "$(printf '%s' "$brief" | _machine_hash)" = "$(jq -r .job.hash "$f")" ] || exit 1
  _osrc_disk_gate job || exit 1
  python3 -I "$_OSRC_FACTORY_DIR/lib/machine_io.py" clone "$repo" "$dest" || exit 1
  cd "$dest" && git checkout -q -b "machine/$1" "$base" && [ "$(git rev-parse HEAD)" = "$base" ] || exit 1
  # No caller-supplied flags or approvals. The worker has its own sign-ins,
  # consent and routing checks. Re-resolving to a different route fails closed.
  unset OSRC_MARK OSRC_WORKTREE
  OSRC_MARK="$(_new_mark)"; export OSRC_MARK
  PROVIDER="$provider"; PROVIDER_EXPLICIT=1; OSRC_PROVIDER_ARG=0
  if [ "$provider" = ccnative ]; then OSRC_ACCOUNT="$(jq -er '.job.account // "default"' "$f")" || exit 1; fi
  if [ "$verb" = edit ]; then
    brief="$brief

Commit the requested edits on the current branch. Do not push or merge."
  fi
  cmd_bg "$verb" -m "$model" -- "$brief" </dev/null
)

_mhost_finish() {
  local id="$1" dir base head dirty branch="machine/$1"
  dir="$(_mhost_checkout "$id")"
  base="$(jq -er .job.base "$(_mhost_file "$id")")" &&
    head="$(git -C "$dir" rev-parse --verify "refs/heads/$branch^{commit}")" &&
    [ "$(git -C "$dir" rev-parse HEAD)" = "$head" ] &&
    git -C "$dir" merge-base --is-ancestor "$base" "$head" &&
    dirty="$(git -C "$dir" status --porcelain --untracked-files=all --ignore-submodules=none)" ||
    { _mhost_end "$id" failed "" "" "result branch missing or unrelated to base"; return; }
  if [ -n "$dirty" ]; then
    _mhost_end "$id" blocked "" "" "uncommitted worker paths: ${dirty:0:2048}"
  else
    _mhost_end "$id" done "$branch" "$head" "" "$2"
  fi
}

_mhost_reconcile() {
  local id="$1" f state bg jd st msg=""
  f="$(_mhost_file "$id")"
  state="$(jq -er .state "$f")" || return 1
  case "$state" in
    accepted)
      if jq -e 'now-.created>=300' "$f" >/dev/null; then _mhost_expire "$id"; fi
      return ;;
    running|canceling) ;;
    *) return 0 ;;
  esac
  bg="$(jq -r '.bg // ""' "$f")" || return 1
  if [ -z "$bg" ]; then
    # Linking and expiring both test for an empty link under the same lock.
    # A late launcher cannot detach after cancellation or expiry wins.
    if [ "$state" = canceling ] && jq -e '.job.route!=null' "$f" >/dev/null; then
      _mhost_end "$id" canceled "" "" "canceled during setup" "" 'select(.bg==null)'
    elif jq -e 'now-.started>=300' "$f" >/dev/null; then
      _mhost_end "$id" failed "" "" "launcher lost before bg started" "" 'select(.bg==null)'
    fi
    return
  fi
  _osrc_id_ok "$bg" || return 1
  jd="$OSRC_JOBS/$bg"
  if [ ! -d "$jd" ]; then _mhost_end "$id" failed "" "" "linked bg job is missing"; return; fi
  if [ "$state" = canceling ]; then
    ( cmd_cancel "$bg" ) >/dev/null 2>&1 || return 1
  fi
  st="$(_reconcile_status "$bg")" || return 1
  _osrc_job_ended "$st" || return 0
  # The supervisor writes the final status just before it saves last.txt.
  if [ "$st" = done ] && [ ! -s "$jd/last.txt" ] && [ -s "$jd/out.log" ]; then
    msg="$(_job_marker "$jd" done | tail -c 10000)"
  elif [ -s "$jd/last.txt" ]; then msg="$(tail -c 10000 "$jd/last.txt")"; fi
  case "$st" in
    done) _mhost_finish "$id" "$msg" ;;
    canceled) _mhost_end "$id" canceled ;;
    blocked|permission-blocked|'done?') _mhost_end "$id" blocked "" "" "bg $bg: $st" "$msg" ;;
    *) _mhost_end "$id" failed "" "" "bg $bg: $st" "$msg" ;;
  esac
}

_mhost_worker() {
  local root="$OSRC_HOME/machine-host" f id once="${1:-}" cap
  case "$once" in ''|--once) ;; *) die "machine worker [--once]" ;; esac
  [ -z "${SSH_CONNECTION:-}${SSH_TTY:-}${SSH_CLIENT:-}" ] || die "machine worker needs the logged-in desktop, not SSH"
  if [ "$(uname -s)" = Darwin ]; then
    [ "$(launchctl managername 2>/dev/null)" = Aqua ] || die "machine worker needs the logged-in Mac desktop"
  fi
  mkdir -p "$root/jobs" "$root/checkouts" || return 1
  cap="$(_osrc_slots_max)"
  while :; do
    jq -cn --argjson cap "$cap" '{time:now,cap:$cap}' > "$root/worker.$$" && mv "$root/worker.$$" "$root/worker.json" || return 1
    while read -r id _; do
      _osrc_id_ok "$id" || continue
      f="$(_mhost_file "$id")"
      _mhost_reconcile "$id" >/dev/null 2>&1
      if jq -e '.state=="accepted"' "$f" >/dev/null && _mhost_start "$id"; then
        _mhost_launch "$id" </dev/null > "$root/$id.log" 2>&1 ||
          _mhost_end "$id" failed "" "" "clone, checkout or launch failed, see machine-host/$id.log" "" 'select(.bg==null and .state=="running")'
      fi
    done < <(_mhost_active)
    [ "$once" != --once ] || return 0
    sleep 3
  done
}
