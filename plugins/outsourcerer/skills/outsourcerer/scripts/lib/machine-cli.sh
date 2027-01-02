# Named computers and the local end of a remote background job.
_machine_hash() { python3 -I "$_OSRC_FACTORY_DIR/lib/machine_io.py" hash; }
_machine_receive() { printf '%s' "$2" | python3 -I "$_OSRC_FACTORY_DIR/lib/machine_io.py" receive "$(_machine_file "$1")"; }

_machine_name() {
  case "$1" in auto|''|[!a-z0-9]*) return 1 ;; esac
  _osrc_id_ok "$1"
}

_machine_target() {
  _machine_name "$1" && cat "$OSRC_HOME/machines/hosts/$1" 2>/dev/null
}

_machine_probe() {
  printf '%s\n' '{"v":1,"op":"doctor","id":"probe"}' | _machine_transport "$@" |
    jq -cse 'select(length==1) | .[0] | select(.v==1 and .id=="probe" and
      (.room | type=="number" and .>=0 and .<=100000 and floor==.) and
      (.gaps | type=="array" and all(type=="string" and test("^(fixable|needs-you) [ -~]+\\z"))))'
}

_machine_doctor() {
  local target probe tool rc=0
  target="$(_machine_target "$1")" || die "machine: unknown computer, use machine add NAME [USER@]HOST"
  for tool in ssh python3 git jq; do
    command -v "$tool" >/dev/null || { echo "fixable install $tool here"; rc=1; }
  done
  [ "$rc" = 0 ] || return 1
  if ! probe="$(_machine_probe "$target" 2>/dev/null)"; then
    echo "needs-you check Remote Login, the host key and SSH access for $target"
    echo "fixable check the remote Outsourcerer installation and jq on PATH"
    return 1
  fi
  jq -r '.gaps[], "free job slots: \(.room)",
    (if (.load|type)!="object" then "load readings: unknown" else empty end),
    (.load // {} | to_entries[] | select(.key | test("^[a-z_]+\\z")) |
     select(.value|type=="number") | "\(.key): \(.value)")' <<<"$probe"
  jq -e '.gaps==[] and .room>0' <<<"$probe" >/dev/null
}

cmd_machine() {
  local action="${1:-}" name="${2:-}" target="${3:-}" dir="$OSRC_HOME/machines/hosts"
  local usage='machine add NAME [USER@]HOST | ls [--json] | rm NAME | doctor NAME | worker [--once] | jobs [--json] | withdraw ID'
  case "$#:$action" in
    1:-h|1:--help) echo "usage: outsourcerer $usage"; return ;;
    2:add|2:rm|2:ls|2:jobs|2:doctor|2:worker|2:withdraw|2:rpc)
      case "$name" in -h|--help) echo "usage: outsourcerer $usage"; return ;; esac ;;
  esac
  umask 077
  case "$action" in
    rpc) _mhost_handle ;;
    worker) shift; _mhost_worker "$@" ;;
    ls|jobs)
      [ "$#" = 1 ] || { [ "$#" = 2 ] && [ "$name" = --json ]; } || die "usage: machine $action [--json]"
      local f rows hint
      if [ "$action" = ls ]; then
        hint='No computers saved. Try outsourcerer machine add NAME HOST.'
        set -- "$dir"/*
      else
        hint='No remote jobs. Try outsourcerer machine ls.'
        set -- "$OSRC_HOME"/machines/jobs/*.json
      fi
      rows="$(for f in "$@"; do
        [ -f "$f" ] || continue
        if [ "$action" = ls ]; then
          jq -cn --arg name "${f##*/}" --arg target "$(cat "$f")" '{name:$name,target:$target}'
        else jq -c '{id,machine,state}' "$f"; fi || exit 1
      done)" || return 1
      [ -n "$rows" ] || echo "$hint" >&2
      if [ "$name" = --json ]; then jq -s . <<<"$rows"
      else jq -r 'if has("target") then [.name,.target] else [.id,.machine,.state] end | @tsv' <<<"$rows"; fi ;;
    add|rm|doctor)
      _machine_name "$name" || die "machine: use a short name starting with a lowercase letter or digit (auto is reserved)"
      case "$action" in
        add)
          [ "$#" -le 3 ] || die "machine add NAME [USER@]HOST"
          target="${target:-$name}"
          [[ "$target" =~ ^([a-zA-Z0-9_][a-zA-Z0-9_.-]*@)?[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]] || die "machine: expected an SSH host or user@host"
          mkdir -p "$dir" && ( set -C; printf '%s\n' "$target" > "$dir/$name" ) || die "machine: cannot add $name (already registered?)" ;;
        rm) [ "$#" = 2 ] && [ -f "$dir/$name" ] && rm "$dir/$name" || die "machine rm needs one registered name" ;;
        doctor) _machine_doctor "$name" ;;
      esac ;;
    withdraw) _machine_exists "$name" || die "machine withdraw needs a sent job id"; _machine_reclaim "$name" ;;
    *) die "$usage" ;;
  esac
}

_machine_bg() {
  local name="$1" verb="$2" root repo base dirty job target id hash brief account="" start_dir="$PWD"
  local OSRC_CAPS="${OSRC_CAPS:-}" OSRC_ACCOUNT="${OSRC_ACCOUNT:-}" OSRC_ACCOUNT_DIR=""
  shift 2
  case "$verb" in run|edit) ;; *) die "machine: use run or edit" ;; esac
  [ -z "${OSRC_CASH_CAP:-}" ] && [ "${OSRC_WORKTREE:-0}" != 1 ] || die "machine: cannot forward cash caps or --worktree"
  while [ "$#" -gt 0 ]; do
    case "$1" in
      -m) [ "${2:-}" = "$_OSRC_PIN_MODEL" ] || die "machine: model changed"; shift 2 ;;
      --cloud-ack|--spend-ok) shift ;;
      --account) OSRC_ACCOUNT="$2"; shift 2 ;;
      --cap=*) OSRC_CAPS="${OSRC_CAPS:+$OSRC_CAPS }${1#--cap=}"; shift ;;
      --cap) OSRC_CAPS="${OSRC_CAPS:+$OSRC_CAPS }$2"; shift 2 ;;
      --) shift; break ;;
      -*) die "machine: unsupported flag $1" ;;
      *) break ;;
    esac
  done
  [ "$#" = 1 ] || die "machine: pass a single quoted brief"
  brief="$1"
  if [ "$_OSRC_PIN_DISP" = ccnative ]; then
    _osrc_account_select
    account="$OSRC_ACCOUNT"
  elif [ -n "$OSRC_ACCOUNT" ]; then die "machine: --account is for Claude only"; fi
  root="$(git rev-parse --show-toplevel)" && cd "$root" || die "machine: run from a Git checkout"
  dirty="$(git status --porcelain=v1 --untracked-files=all --ignore-submodules=none)" || die "machine: cannot inspect checkout"
  [ -z "$dirty" ] || die "machine: commit or stash these paths first:
$dirty"
  repo="$(git config --get remote.origin.url)" && base="$(git rev-parse --verify HEAD)" || die "machine: need origin and a committed HEAD"
  hash="$(printf '%s' "$brief" | _machine_hash)" || die "machine: cannot hash brief"
  job="$(jq -cn --arg repo "$repo" --arg base "$base" --arg brief "$brief" --arg hash "$hash" \
    --arg verb "$verb" --arg provider "$PROVIDER" --arg model "$_OSRC_PIN_MODEL" --arg disp "$_OSRC_PIN_DISP" \
    --arg account "${account:-default}" '{repo:$repo,base:$base,brief:$brief,hash:$hash,verb:$verb,account:$account,
      route:{provider:$provider,model:$model,disp:$disp}}')" || die "machine: cannot encode job"
  _machine_valid_job <<<"$job" && jq -Rse 'utf8bytelength < 64000' <<<"$job" >/dev/null ||
    die "machine: need a credential-free HTTPS or Git SSH origin, a valid route and a brief below 64 KB"
  _secret_scan "$brief" "$_OSRC_PIN_DISP" hosted || die "machine: secret check failed"
  [ "${OSRC_SECRET_HIT_COUNT:-0}" = 0 ] || die "machine: remove possible secrets from the brief"
  target="$(_machine_target "$name")" || die "machine: unknown computer $name"
  id="m-$(_new_job_id)"
  _machine_reserve "$id" "$verb" "$brief" || die "machine: could not reserve plan usage"
  if ! _machine_offer "$id" "$name" "$job" "$target" "$root"; then
    _machine_exists "$id" || die "machine: could not save the offer"
    echo "machine: can't check whether it started. Use status $id, do not resubmit." >&2
  elif [ "${_bg_on:-}" = auto ] && jq -e '
       .state=="refused" and .known=="refused" and (.cancel|not) and (.withdraw|not)
     ' "$(_machine_file "$id")" >/dev/null; then
    cd "$start_dir" || return 1
    printf 'machine: %s refused %s (%s), joining the local background queue.\n' "$name" "$id" \
      "$(jq -r '.reason | gsub("[[:cntrl:]]";" ") | .[:160]' "$(_machine_file "$id")")" >&2
    _bg_on=""
    return 0
  fi
  echo "$id"
  if [ "$(_machine_get "$id" state)" = refused ]; then
    jq -r '"machine: refused, " + (.reason | gsub("[[:cntrl:]]";" ") | .[:160])' "$(_machine_file "$id")" >&2
  fi
  echo "machine: $name, $(_machine_get "$id" state). Use wait $id or cancel $id." >&2
}

# Two Macs using the same subscription do not get two daily allowances.
# Count even an unanswered offer here since it may have started there.
_machine_reserve() (
  local lock="$OSRC_HOME/machines/usage.lock" OSRC_RUN_ID="$1" OSRC_LOOP_RUN_ID="" OSRC_LEDGER_FORCE=1
  mkdir -p "$OSRC_HOME/machines" && _osrc_lock "$lock" || return 1
  trap '_osrc_unlock "$lock"' EXIT
  _quota_gate "$_OSRC_PIN_DISP" "$_OSRC_PIN_MODEL" || return 1
  record_ledger "$PROVIDER" "$_OSRC_PIN_MODEL" machine "$2" "$3" "" "$(_quota_lane_key "$_OSRC_PIN_DISP")"
  jq -Rne --arg id "$1" 'any(inputs | fromjson?; .run_id==$id)' "$OSRC_LEDGER" >/dev/null
)

_machine_show() {
  local action="$1" id="$2" f
  if [ "$id" = --json ]; then id="$3"; action=--json
  elif [ "${3:-}" = --json ]; then action=--json; fi
  f="$(_machine_file "$id")"
  if [ "$action" = cancel ]; then _machine_cancel "$id"; else _machine_sync "$id"; fi
  if [ "$action" = --json ]; then
    jq -c '{id,machine,status:.state,state,known,reason,branch,head}' "$f"
  else
    jq -r '[.id,.machine,.state,.reason,.branch,.head] | map(select(.!=null and .!="")) | join(" ") | gsub("[[:cntrl:]]";" ")' "$f"
    [ "$action" != result ] || jq -r '.result // "" | gsub("[\u001b\u009b]";"")' "$f"
  fi
  case "$action:$(_machine_get "$id" state)" in cancel:unknown|result:unknown) return 1 ;; esac
  return 0
}

_machine_wait() {
  local start=$SECONDS state last=""
  while :; do
    _machine_sync "$1"
    state="$(_machine_get "$1" state)"
    if [ "$state" != "$last" ]; then printf '%s %s %s\n' "$1" "$state" "$(_machine_get "$1" branch)" >&2; last="$state"; fi
    case "$state" in done) return 0 ;; blocked) return 3 ;; failed|refused|canceled|'') return 1 ;; esac
    [ "$2" != 1 ] || [ $((SECONDS-start)) -lt "$3" ] || return 124
    sleep 2
  done
}
