# factory-start.sh: `plan start`, the one entry from a list of tasks to a running plan (lane osrc-l5).
# Reached through cmd_plan's `cmd_plan_<sub>` dispatch in factory-tasks.sh. It only calls the task store
# (_plan_cli_new, _task_cli_add) and the scheduler (cmd_plan_run), so the old flow stays the one path:
# every task still goes through `task add`, every launch through `plan run`.
#
#   outsourcerer plan start <plan> <tasks-file|-> [--goal "..."] [--max-parallel N] [--run] [--dry-run]
#
# A tasks file has one task per line; blank lines and lines starting with # are skipped:
#   <key> | <what to do> [| after=k1,k2] [| files=src/a.sh,docs/] [| shape=ship|scout]
#         [| verb=run|research|edit|yolo] [| model=m] [| provider=p] [| check=cmd] [| retries=N]
#         [| hold=question [| default=answer | until=+2h] [| risk=reversible|irreversible|paid|publish]]
# `after` names keys of EARLIER lines, so a list can never form a cycle. Tasks with no `after` start
# together, up to the launch cap. Shared `files` never order tasks (each ship task branches from the
# plan base, so waiting would not give it the earlier work); the overlap is reported instead. hold=
# with default= and until= goes ahead with the default at the deadline unless risk= is
# irreversible/paid/publish. The default `check` is the repo profile's (lib/factory-parallel.sh).
# Default: one `plan run --once` pass, which launches the first wave and returns; --run drives the
# plan to the end. A rerun reuses the plan and skips keys that are already task titles in it; a line
# that changed since its task was added is refused (the plan would silently run the old spec).

_plan_cli_help() {
  cat <<'EOF'
outsourcerer plan new <name> [--goal "..."] [--repo <path> | --no-repo] [--base <branch>] [--no-use] [--share-findings|--no-share-findings]
outsourcerer plan ls
outsourcerer plan show|status [name]
outsourcerer plan share <name> on|off|auto
outsourcerer plan use <name>
outsourcerer plan rm <name> [--force]
outsourcerer plan run [name] ...        plan auto [status|on|off] [name]   (needs factory-flow.sh)
outsourcerer plan start <name> <tasks-file|-> [--dry-run] [--run] [--share-findings|--no-share-findings]
EOF
}

_osrc_fs_usage() {
  echo 'usage: plan start <plan> <tasks-file|-> [--goal "..."] [--max-parallel N] [--run] [--share-findings|--no-share-findings] [--differ[=KIND]] [--dry-run]'
  echo '  each line: <key> | <what to do> [| after=k1,k2] [| files=a,b] [| shape=ship|scout] [| judge=true] [| share=on|off] [| hold=question] ...'
}

# _osrc_fs_conflict <list-a> <list-b> (one path per line) -> "a -> b" for the first pair that is equal
# or nested (one a folder of the other), nothing when disjoint.
_osrc_fs_conflict() {
  awk 'NR == FNR { if ($0 != "") a[++n] = $0; next } $0 != "" { for (i = 1; i <= n; i++)
    if (a[i] == $0 || index(a[i], $0 "/") == 1 || index($0, a[i] "/") == 1) { print a[i] " -> " $0; exit } }' \
    <(printf '%s\n' "$1") <(printf '%s\n' "$2")
}

# _osrc_fs_lookup <map> <key> -> the value of "key=value" in a space-separated map (exact key match).
_osrc_fs_lookup() {
  local w
  for w in $1; do case "$w" in "$2="*) printf '%s' "${w#"$2="}"; return 0 ;; esac; done
}

# _osrc_fs_linehash <fields...> -> one checksum of a parsed task line (recorded on the task as start_line).
# "v2:" marks a hash taken over every field; older records were taken with the options field
# (shape, verb, model, provider, check, retries, hold) already emptied, so they are compared that way.
_osrc_fs_linehash() { printf 'v2:'; printf '%s\036' "$@" | cksum | tr ' ' _; }

# _osrc_fs_line_same <recorded> <key> <prompt> <after> <files> <extra> <hold> -> rc 0 when the line
# is the one its task was added from.
_osrc_fs_line_same() {
  local old="$1"; shift
  case "$old" in
    v2:*) [ "$old" = "$(_osrc_fs_linehash "$@")" ] ;;
    *) [ "$old" = "$(printf '%s\036' "$1" "$2" "$3" "$4" "" "$6" | cksum | tr ' ' _)" ] ;;
  esac
}

# _osrc_fs_trim <text> -> without leading and trailing blanks.
_osrc_fs_trim() { local v="$1"; v="${v#"${v%%[![:space:]]*}"}"; printf '%s' "${v%"${v##*[![:space:]]}"}"; }

# _osrc_fs_parse <file> -> validated rows "key<FS>prompt<FS>after<FS>files<FS>extra-args<FS>hold" (FS = \036,
# never whitespace, so empty fields survive `read`). after/files are comma lists; extra-args and hold
# are "--opt<US>value<US>..." (US = \037); hold is `task hold`'s args when default/until/risk is set.
_osrc_fs_parse() {
  local file="$1" line n=0 key prompt f k v after files extra seen=" " a us hq hold
  us="$(printf '\037')"
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    line="$(_osrc_fs_trim "$(printf '%s' "$line" | tr -d '\r')")"
    case "$line" in ''|\#*) continue ;; *'|'*) ;; *) die "plan start: line $n needs '<key> | <what to do>'" ;; esac
    key="$(_osrc_fs_trim "${line%%|*}")"; line="${line#*|}"
    prompt="$(_osrc_fs_trim "${line%%|*}")"
    case "$line" in *'|'*) line="${line#*|}" ;; *) line="" ;; esac
    case "$key" in ''|*[!A-Za-z0-9_.-]*) die "plan start: line $n: key '$key' may hold only letters, digits, dot, dash and underscore" ;; esac
    case "$seen" in *" $key "*) die "plan start: line $n: key '$key' is used twice" ;; esac
    [ -n "$prompt" ] || die "plan start: line $n ($key) says nothing to do"
    after=""; files=""; extra=""; hq=""; hold=""
    while [ -n "$line" ]; do
      f="$(_osrc_fs_trim "${line%%|*}")"
      case "$line" in *'|'*) line="${line#*|}" ;; *) line="" ;; esac
      [ -n "$f" ] || continue
      case "$f" in *=*) ;; *) die "plan start: line $n ($key): '$f' is not key=value" ;; esac
      k="$(_osrc_fs_trim "${f%%=*}")"; v="$(_osrc_fs_trim "${f#*=}")"
      # Nothing strips quotes here, so check="bash t.sh" would look for one file of that name and fail every finished job.
      case "$v" in \"*\"|\'*\') a="${v#?}"; a="${a%?}"
        case "$a" in *[\"\']*) ;; *) die "plan start: line $n ($key): $k=$v: take the quotes off; everything up to the next | is the value" ;; esac ;;
      esac
      case "$k" in
        after) after="$(printf '%s' "$v" | tr -d ' ')"
          case "$after" in *[!A-Za-z0-9_.,-]*) die "plan start: line $n ($key): after=$after may list only keys, separated by commas" ;; esac
          for a in $(printf '%s' "$after" | tr ',' ' '); do
            case "$seen" in *" $a "*) ;; *) die "plan start: line $n ($key): after=$a names no earlier line (list a task before the tasks that wait for it)" ;; esac
          done ;;
        files) files="$v" ;;
        share) case "$v" in on|off) extra="$extra--share$us$v$us" ;; *) die "plan start: line $n ($key): share needs on or off" ;; esac ;;
        independent) case "$v" in true|false) extra="$extra--independent$us$v$us" ;; *) die "plan start: line $n ($key): independent needs true or false" ;; esac ;;
        judge) case "$v" in true|false) extra="$extra--judge$us$v$us" ;; *) die "plan start: line $n ($key): judge needs true or false" ;; esac ;;
        shape|verb|model|provider|check|retries) extra="$extra--$k$us$v$us" ;;
        hold) hq="$v"; extra="$extra--hold$us$v$us" ;;
        default|until|risk) hold="$hold--$k$us$v$us" ;;
        *) die "plan start: line $n ($key): unknown field '$k' (after, files, shape, verb, model, provider, judge, independent, share, check, retries, hold, default, until, risk)" ;;
      esac
    done
    [ -z "$hold" ] || [ -n "$hq" ] || die "plan start: line $n ($key): default=, until= and risk= belong to a hold=question"
    [ -z "$hold" ] || hold="--reason$us$hq$us$hold"
    case "$extra" in *"--shape$us"*) ;; *) [ -z "$files" ] || extra="$extra--shape${us}ship$us" ;; esac
    seen="$seen$key "
    printf '%s\036%s\036%s\036%s\036%s\036%s\n' "$key" "$prompt" "$after" "$files" "$extra" "$hold"
  done < "$file"
  [ "$seen" != " " ] || die "plan start: $file lists no tasks"
}

# _osrc_fs_files <comma-list> -> one normalized path per line.
_osrc_fs_files() { printf '%s' "$1" | tr ',' '\n' | sed 's#^ *##; s# *$##; s#^\./##; s#/*$##'; }

# _osrc_fs_order <rows> -> one line per task: "starts now" or its declared `after`, then a note for
# every pair of tasks whose files overlap (they still run side by side; nothing orders by files).
_osrc_fs_order() {
  local rows="$1" key prompt after files extra hold k2 p2 a2 f2 e2 h2 cp
  while IFS="$(printf '\036')" read -r key prompt after files extra hold; do
    if [ -n "$after" ]; then printf '  %-16s after %s (declared)\n' "$key" "$(printf '%s' "$after" | sed 's/,/, /g')"
    else printf '  %-16s starts now\n' "$key"; fi
  done <<EOF
$rows
EOF
  while IFS="$(printf '\036')" read -r key prompt after files extra hold; do
    [ -n "$files" ] || continue
    while IFS="$(printf '\036')" read -r k2 p2 a2 f2 e2 h2; do
      [ "$k2" != "$key" ] || break
      cp="$(_osrc_fs_conflict "$(_osrc_fs_files "$files")" "$(_osrc_fs_files "$f2")")"
      [ -n "$cp" ] || continue
      printf '  note: %s and %s both touch %s\n' "$key" "$k2" "$cp"
    done <<EOF
$rows
EOF
  done <<EOF
$rows
EOF
}

cmd_plan_start() {
  local plan="" file="" goal="" max="" run=0 dry=0 rows key prompt after files extra hold tid deps a map=" " us out reuse=0 lh
  local -a args
  local share_flag="" differ="" batch="" _dc_plan_card=null
  while [ $# -gt 0 ]; do
    case "$1" in
      --share-findings|--no-share-findings) share_flag="$1"; shift ;;
      --differ) differ=auto; shift ;; --differ=?*) differ="${1#*=}"; shift ;;
      --goal) _factory_optval "$1" $# || return 1; goal="$2"; shift 2 ;;
      --max-parallel) _factory_optval "$1" $# || return 1; max="$2"; shift 2 ;;
      --run) run=1; shift ;;
      --dry-run) dry=1; shift ;;
      -h|--help) _osrc_fs_usage; return 0 ;;
      -?*) die "plan start: unknown option '$1'. $(_osrc_fs_usage | head -1)" ;;
      *) if [ -z "$plan" ]; then plan="$1"; elif [ -z "$file" ]; then file="$1"; else die "plan start: too many arguments. $(_osrc_fs_usage | head -1)"; fi; shift ;;
    esac
  done
  [ -n "$plan" ] && [ -n "$file" ] || die "$(_osrc_fs_usage | head -1)"
  local max_set=""
  if [ -n "$max" ]; then max_set=--max-parallel; elif [ -n "${OSRC_FACTORY_PARALLEL:-}" ]; then max_set=OSRC_FACTORY_PARALLEL
  elif [ -n "$(_osrc_fp_get factory parallel)" ]; then max_set="the repo profile's parallel"; fi
  if [ "$file" = - ]; then rows="$(_osrc_fs_parse /dev/stdin)" || return 1
  else [ -f "$file" ] || die "plan start: no such tasks file: $file"; rows="$(_osrc_fs_parse "$file")" || return 1; fi
  if [ -n "$differ" ]; then
    [ "$share_flag" != --share-findings ] || _finding_refuse
    batch="$(_difference_plan "$differ")" || return 1
    if [ "$dry" = 1 ]; then printf '%s' "$batch" | _osrc_fp_jq -r '.cards[] | .label + "\n" + .body + "\n"'; fi
  fi
  local ntask capline; ntask="$(printf '%s\n' "$rows" | awk -F "$(printf '\036')" '$1 != "" { c++ } END { print c + 0 }')"
  max="$(_osrc_fp_max_parallel "$max" "$ntask")" || return 1
  if [ -z "$max_set" ]; then capline="$(_osrc_fo_auto_cap "$ntask")"; echo "Launch cap $max, from this machine: ${capline#*	}"
  else echo "Launch cap $max, set by $max_set."; fi
  _osrc_fo_report "$rows" "$max"
  echo "Order (up to $max at once; ready tasks start together):"
  _osrc_fs_order "$rows"
  [ "$dry" = 0 ] || { echo "(dry run: nothing was created)"; return 0; }
  # An existing plan is reused when it holds some of these tasks, or none at all (a first `task add`
  # that failed right after the plan was created: the message says to rerun the same list).
  if [ -f "$(_plan_dir "$plan")/plan.json" ]; then
    _task_list "$plan" | _osrc_fp_jq -e --argjson ks "$(printf '%s\n' "$rows" | cut -d "$(printf '\036')" -f1 | jq -R . | jq -cs .)" \
      'length == 0 or any(.[]; .title as $t | $ks | index($t))' >/dev/null 2>&1 \
      || die "plan start: plan '$plan' already exists and none of its tasks are in $file. Pick a new plan name (or add tasks with task add)."
    [ -z "$goal" ] || echo "plan '$plan' exists, so --goal is ignored (the plan keeps its goal)."
    reuse=1
    # Before anything is added: a line edited since its task was added would be skipped and the old
    # spec would run. Refuse and name them (tasks added before start_line existed are not compared).
    local changed="" old
    while IFS="$(printf '\036')" read -r key prompt after files extra hold; do
      tid="$(_task_list "$plan" | _osrc_fp_jq -r --arg k "$key" '[.[] | select(.title == $k)] | first | .id // empty')"
      [ -n "$tid" ] || continue
      old="$(_task_get "$plan" "$tid" | _osrc_fp_jq -r '.start_line // ""')"
      [ -z "$old" ] || _osrc_fs_line_same "$old" "$key" "$prompt" "$after" "$files" "$extra" "$hold" || changed="$changed '$key' ($tid)"
    done <<EOF
$rows
EOF
    [ -z "$changed" ] || die "plan start: these lines changed since their tasks were added:$changed. The plan keeps the first version of each task. To add more tasks, put those lines back as they were and append the new lines, then rerun: outsourcerer plan start $plan $file (or add one task with: outsourcerer task add <key> --plan $plan --prompt \"...\"). Change an existing task with the task commands, or start the edited list under a new plan name."
    echo "plan '$plan' exists; tasks already in it are kept, the rest are added."
    case "$share_flag" in --share-findings) cmd_plan_share "$plan" on || return 1 ;; --no-share-findings) cmd_plan_share "$plan" off || return 1 ;; esac
  else _plan_cli_new "$plan" ${share_flag:+"$share_flag"} ${goal:+--goal "$goal"} >/dev/null || return 1; fi
  us="$(printf '\037')"
  while IFS="$(printf '\036')" read -r key prompt after files extra hold; do
    if [ "$reuse" = 1 ]; then
      tid="$(_task_list "$plan" | _osrc_fp_jq -r --arg k "$key" '[.[] | select(.title == $k)] | first | .id // empty')"
      if [ -n "$tid" ]; then map="$map$key=$tid "; continue; fi
    fi
    lh="$(_osrc_fs_linehash "$key" "$prompt" "$after" "$files" "$extra" "$hold")"; deps=""
    for a in $(printf '%s' "$after" | tr ',' ' '); do deps="$deps,$(_osrc_fs_lookup "$map" "$a")"; done
    args=()
    while [ -n "$extra" ]; do args+=("${extra%%"$us"*}"); extra="${extra#*"$us"}"; done
    case " ${args[*]+${args[*]}} " in *" --check "*) ;; *)
      [ -z "$(_osrc_fp_check)" ] || args+=(--check "$(_osrc_fp_check)") ;; esac
    local _rules_add_now=true
    if [ -n "$batch" ]; then
      _dc_plan_card="$(printf '%s' "$batch" | _osrc_fp_jq -ce --arg k "$key" '.cards[] | select(.label==$k)')" || return 1
    fi
    [ -z "$hold" ] || _rules_add_now=false
    out="$(_task_cli_add "$key" --prompt "$prompt" --plan "$plan" ${deps:+--deps "${deps#,}"} ${files:+--files "$files"} \
      ${args[@]+"${args[@]}"} 2>&1)" || die "plan start: could not add '$key': $(printf '%s' "$out" | tail -1). Rerun the same list to finish the plan."
    tid="$(printf '%s\n' "$out" | grep -E '^t[0-9]+$' | head -1)"
    [ -n "$tid" ] || die "plan start: '$key' was added but no task id came back: $out"
    _task_update "$plan" "$tid" '.start_line = $h' --arg h "$lh" >/dev/null 2>&1
    map="$map$key=$tid "
    # The task is already held (--hold); this adds its default, deadline and risk. On failure it stays
    # held for the captain, which is the safe side.
    printf '%s\n' "$out" | sed -n '/^Rule /p'
    [ -n "$hold" ] || continue
    args=(); while [ -n "$hold" ]; do args+=("${hold%%"$us"*}"); hold="${hold#*"$us"}"; done
    out="$(_task_cli_hold "$tid" --plan "$plan" "${args[@]}" 2>&1)" \
      || die "plan start: '$key' is held, but its default could not be set: $(printf '%s' "$out" | tail -1)"
    printf '%s\n' "$out" | sed -n '/^Rule /p'
  done <<EOF
$rows
EOF
  echo "plan '$plan' holds $(printf '%s' "$map" | wc -w | tr -d ' ') task(s):$(printf '%s' "$map" | sed 's/=/ -> /g')"
  if [ "$run" = 1 ]; then cmd_plan_run "$plan" --max-parallel "$max"; return $?; fi
  cmd_plan_run "$plan" --once --max-parallel "$max"
  local rc=$?
  [ "$rc" = 124 ] && { _pa_enabled && echo "Watch it with: outsourcerer plan run $plan   (or carry on: it advances by itself)" || echo "Keep it moving with: outsourcerer plan run $plan"; return 0; }
  return "$rc"
}
