# lib/verdict.sh — a check's result becomes something `advise` can learn from. The acceptance check is
# the only judge: a pass or a real test failure is recorded against the worker that actually ran, and
# a check that could not run says nothing about the worker. State map: docs/STATE-MACHINES.md.

# _verdict_outcome <check-rc> [check-output-file] -> "outcome<TAB>reason".
# 124 timeout, 125 not started, 126/127 a missing command, >=128 killed: the machine's fault, never `failed`.
_verdict_outcome() {
  local rc="${1:-}" out="${2:-}"
  case "$rc" in ''|*[!0-9]*) return 1 ;; esac
  if [ "$rc" = 0 ]; then printf 'passed\t'; return 0; fi
  case "$rc" in
    124) printf 'blocked\ttimeout'; return 0 ;;
    125|126|127) printf 'blocked\tmissing_tool'; return 0 ;;
  esac
  if [ "$rc" -ge 128 ]; then printf 'blocked\texternal_kill'; return 0; fi
  # `make`/`npm` hide a missing command or a full disk behind their own exit code.
  if [ -n "$out" ]; then
    if [ ! -f "$out" ] || [ ! -r "$out" ] ||
       tail -n 40 "$out" 2>/dev/null | grep -E 'command not found|: not found$|No space left on device' >/dev/null 2>&1; then
      printf 'blocked\tmissing_tool'; return 0
    fi
  fi
  printf 'failed\ttest_failure'
}

# _verdict_ran <run-id> -> "lane<TAB>model<TAB>task_class" of the worker that REALLY ran, from its ledger
# row. A lane can fall back mid-run, so the requested model is not evidence. rc1 = unknown: teach nothing.
_verdict_ran() {
  local row
  [ -n "${1:-}" ] && have jq && [ -f "$OSRC_LEDGER" ] || return 1
  row="$(grep -F -- "$1" "$OSRC_LEDGER" 2>/dev/null | jq -rR --arg r "$1" '
    fromjson? // empty | select(.run_id==$r and .verb!="fallback" and (.model//"")!="")
    | [(.lane // .provider // ""), (if .model_check=="mixed" then ""
        elif .model_check=="mismatch" then ((.observed_model | strings | select(.!="unknown")) // "")
        else .model end),
        (.task_class // "")] | @tsv' 2>/dev/null | tail -n 1)"
  case "$row" in $'\t'*|*$'\t\t'*) return 1 ;; esac
  [ -n "$row" ] || return 1
  printf '%s' "$row"
}

# _verdict_loop <loop-id> <attempt> <check-rc> <check-output> <task>: one row per graded loop attempt.
# The delegate ran with OSRC_LOOP_RUN_ID=<loop-id>-a<attempt>, which is what joins it to its ledger row.
_verdict_loop() {
  local rid="$1-a$2" m ran lane model
  m="$(_verdict_outcome "$3" "$4")" && ran="$(_verdict_ran "$rid")" || return 0
  lane="${ran%%$'\t'*}"; ran="${ran#*$'\t'}"; model="${ran%%$'\t'*}"
  # Class from the user's task: the attempt's own prompt also carries the check's output.
  record_outcome "${m%%$'\t'*}" "${m#*$'\t'}" "$2" "$rid" "$lane" "$model" "$(_classify_task "$5")" "$(_repo_key)" || true
  return 0
}

_verdict_rows() {
  local f
  while IFS= read -r f; do
    grep -F -- "$1" "$f" 2>/dev/null || true
  done < <(_outcomes_files) | jq -cR --arg id "$1" '
    fromjson? // empty | select(.event=="outcome" and .run_id==$id)'
}

# A route or ledger entry can precede the final lane and repository.
_verdict_worker() {
  jq -r '
    select(.outcome=="completed_unverified" or .outcome=="abandoned" or
      (.outcome=="blocked" and .reason!="missing_tool" and .reason!="timeout" and .reason!="external_kill"))
    | select(all(.lane,.model,.task_class; type=="string" and length>0)
        and (.repo_key | strings | test("^[0-9]+$")))
    | [.lane,.model,.task_class,.repo_key] | @tsv' | tail -n 1
}

# Ending rows can follow grades in the file listing. Keep append order for
# checks in the same second, including a failure followed by a passing retry.
_verdict_latest() {
  jq -rs 'map(select(.outcome=="passed" or .outcome=="failed" or
    (.outcome=="blocked" and (.reason=="timeout" or .reason=="external_kill" or .reason=="missing_tool"))))
    | sort_by(.ts) | last // empty | [.outcome,.reason//""] | join(":")'
}

_verdict_save() {
  local tmp
  tmp="$(mktemp "$1.XXXXXXXX")" || return 1
  printf '%s\n' "$2" > "$tmp" && mv "$tmp" "$1" && return 0
  rm -f "$tmp"
  return 1
}

# Serialize the check and finish callbacks. Either can arrive first. Save only the
# classified result and head, never the command or its output.
_verdict_job() (
  local jid="${1:-}" crc="${2:-}" head="${3:-}" out="${4:-}" gate="${5:-0}" m oc
  local jd="$OSRC_JOBS/$jid" row seen="" seen_head="" reason="" receipt history
  [ -n "$jid" ] && [ -d "$jd" ] && have jq || return 0
  if [ "$crc" != flush ]; then
    [ -n "$head" ] && m="$(_verdict_outcome "$crc" "$out")" || return 0
    oc="${m%%$'\t'*}"; reason="${m#*$'\t'}"
    [ "$oc" != passed ] || [ "$gate" = 0 ] || return 0
  fi
  umask 077
  _state_lock_acquire "$jd/.verdict" || return 0
  trap '_state_lock_release "$jd/.verdict"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  if [ "$crc" = flush ]; then
    [ -s "$jd/.verdict-pending" ] && read -r oc head reason < "$jd/.verdict-pending" || return 0
    case "$oc:$reason" in passed:|failed:test_failure|blocked:timeout|blocked:external_kill|blocked:missing_tool) ;; *) return 0 ;; esac
    [ -n "$head" ] || return 0
  fi
  if [ -s "$jd/verdict" ] && read -r seen seen_head < "$jd/verdict" && [ -n "$seen_head" ]; then
    [ "$seen_head" = "$head" ] && [ "$seen" != "$oc" ] || return 0
  fi
  receipt="$(jq -r '.head_sha // empty' "$jd/worktree.json" 2>/dev/null)" || receipt=""
  if [ -n "$receipt" ] && [ "$receipt" != "$head" ] &&
     ! grep -Fxq -- "$receipt $head" "$jd/harness-commit" 2>/dev/null; then
    [ "$crc" != flush ] || rm -f "$jd/.verdict-pending"
    return 0
  fi
  history="$(_verdict_rows "$jid")" || return 0
  row="$(_verdict_worker <<<"$history")"
  [ "$crc" = flush ] || _verdict_save "$jd/.verdict-pending" "$oc $head $reason" || return 0
  [ -n "$receipt" ] && [ -n "$row" ] || return 0
  local lane model tc rk
  lane="${row%%$'\t'*}"; row="${row#*$'\t'}"; model="${row%%$'\t'*}"; row="${row#*$'\t'}"; tc="${row%%$'\t'*}"; rk="${row#*$'\t'}"
  if [ -s "$jd/meta.json" ]; then
    model="$(jq -er --arg route "$model" '
      select(.model_check!="mixed") |
      if .model_check=="mismatch" then .observed_model | strings | select(.!="" and .!="unknown") else $route end' "$jd/meta.json")" || return 0
  fi
  # An interrupted marker write may have left a successful append. Read all
  # monthly files both times so a rollover cannot hide that append.
  if [ "$(_verdict_latest <<<"$history")" != "$oc:$reason" ]; then
    record_outcome "$oc" "$reason" "" "$jid" "$lane" "$model" "$tc" "$rk" || return 0
    [ "$(_verdict_rows "$jid" | _verdict_latest)" = "$oc:$reason" ] || return 0
  fi
  _verdict_save "$jd/verdict" "$oc $head" || return 0
  rm -f "$jd/.verdict-pending"
  return 0
)

# _verdict_gate <job-id> <gate-rc>: _verdict_job from the ship gate's own fields (factory-land.sh _FG_*).
_verdict_gate() {
  [ "${_FG_CHANGED:-0}" = 0 ] || return 0
  _verdict_job "${1:-}" "${_FG_CHECK_RC:-}" "${_FG_HEAD:-}" "${_FG_OUT:-}" "${2:-1}"
}

# Three fresh results carry 3/(8+3) of the estimate, just over a quarter.
_OSRC_HISTORY_MIN=3
# _history_fold <category> <repo-key> [--advice] <outcome-file>...
# --advice gates the raw lane estimate and appends unweighted counts after field 7
# (after the optional revert marker in field 8 for models).
#   H|lane|mult|n_eff|passed_eff|scope|provider failures (24h)
#   HM|lane|model|mult|n_eff|passed_eff|scope     only with >=3 results for that model on that lane
# Shrinks toward a neutral 0.70 (K=8), 60-day half-life, 90-day window, clamped to +/-20%. No history
# means 1.00. This repo's results win over all repos once there are 3 fresh ones. One malformed line
# never kills the fold, and a run counts once: its newest verdict.
_history_fold() {
  local cat="$1" rk="$2" advice=0; shift 2
  if [ "${1:-}" = --advice ]; then advice=1; shift; fi
  jq -rR --arg cat "$cat" --arg rk "$rk" --arg learn "${OSRC_LEARN_REVERTS:-0}" '
    fromjson? // empty
    | select(.survival_sha == null or $learn=="1")
    | select(.event=="outcome" and .task_class==$cat and (.lane|type)=="string"
           and (.outcome=="passed" or .outcome=="failed" or .outcome=="reverted" or .outcome=="blocked"))
    | (try (.ts|fromdateiso8601) catch null) as $t | select($t != null)
    | ((now - $t) / 86400) as $age | select($age <= 90)
    | [ .lane, (if .repo_key==$rk then 1 else 0 end), (if $age<0 then 0 else $age end),
        (if .outcome=="passed" then 1 else 0 end), .outcome, (.reason//""|tostring), (.model//""|tostring), (.run_id//""|tostring), (.survival_sha // "") ]
    | @tsv' "$@" 2>/dev/null | awk -F'\t' -v minimum="$_OSRC_HISTORY_MIN" -v advice="$advice" '
    function add(k,r,w,p){ tw[k]+=w; tp[k]+=w*p; tc[k]++; passes[k]+=p
      if(r==1){ rw[k]+=w; rp[k]+=w*p; rc[k]++; local_passes[k]+=p } }
    function fold(k,   K,prior,m){ K=8; prior=0.70
      if(rc[k]>=minimum && rw[k]>=2.5){ n=rw[k]; s=rp[k]; sc="repo"; count=rc[k]; passed=local_passes[k] }
      else { n=tw[k]; s=tp[k]; sc="global"; count=tc[k]; passed=passes[k] }
      m=((K*prior)+s)/(prior*(K+n)); if(m<0.80)m=0.80; if(m>1.20)m=1.20
      if(advice && count<minimum) m=1
      return sprintf("%.2f|%.2f|%.2f|%s",m,n,s,sc) }
    NF<8 { next }
    $5=="blocked" { if($6=="provider_error" && $3<=1){ bf[$1]++; lanes[$1]=1 } next }
    $9!="" { reverted[$8]=$0; next }
    { row[($8=="")?"line " NR:$8]=$0 }
    END{
      for(id in row){ split(row[id],F,"\t"); lanes[F[1]]=1; add(F[1],F[2],0.5^(F[3]/60),F[4]) }
      # A revert replaces that job only for this model. Other models keep the lane prior.
      for(id in reverted) row[id]=reverted[id]
      for(id in row){ split(row[id],F,"\t"); w=0.5^(F[3]/60)
        m=F[7]; sub(/@[^@]*$/,"",m); gsub(/\|/,"",m)
        if(m!=""){ k=F[1] "|" m; models[k]=1; add(k,F[2],w,F[4])
          if(id in reverted){ rev[k]++; local_rev[k]+=F[2] } } }
      for(l in lanes) {
        result=fold(l)
        if(!tc[l]) result="1.00|0.00|0.00|none"
        printf "H|%s|%s|%d%s\n",l,result,bf[l]+0,(advice?sprintf("|%d|%d",count,passed):"") }
      for(k in models) if(tc[k]>=minimum){ result=fold(k)
        marker=((sc=="repo"?local_rev[k]:rev[k])>0?"|revert":(advice?"|":""))
        printf "HM|%s|%s%s%s\n",k,result,marker,(advice?sprintf("|%d|%d",count,passed):"") } }'
}

# _history_pick <rows> <lane> <resolved-model> -> "mult|n_eff|passed_eff|scope" as the scorer used it.
_history_pick() {
  printf '%s\n' "$1" | awk -F'|' -v l="$2" -v m="${3%@*}" -v mode="${4:-}" -v minimum="$_OSRC_HISTORY_MIN" '
    $1=="HM" && $2==l && $3==m { hm=$4"|"$5"|"$6"|"$7" (this model)"; mc=$9; mp=$10 }
    $1=="H"  && $2==l { h=$3"|"$4"|"$5"|"$6; failures=$7; lc=$8; lp=$9 }
    END{ result=(hm!="")?hm:((h!="")?h:"1.00|0.00|0.00|none")
      if(mode=="--details") result=result sprintf("|%d|%d|%d|%d",hm!=""?mc:lc,hm!=""?mp:lp,minimum,failures)
      print result }'
}
