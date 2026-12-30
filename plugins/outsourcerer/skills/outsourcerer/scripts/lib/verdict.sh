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
  if [ -n "$out" ] && [ -f "$out" ] && tail -n 40 "$out" 2>/dev/null | grep -qE 'command not found|: not found$|No space left on device'; then
    printf 'blocked\tmissing_tool'; return 0
  fi
  printf 'failed\ttest_failure'
}

# _verdict_ran <run-id> -> "lane<TAB>model<TAB>task_class" of the worker that REALLY ran, from its ledger
# row. A lane can fall back mid-run, so the requested model is not evidence. rc1 = unknown: teach nothing.
_verdict_ran() {
  local row
  [ -n "${1:-}" ] && have jq && [ -f "$OSRC_LEDGER" ] || return 1
  row="$(tail -n 2000 "$OSRC_LEDGER" 2>/dev/null | grep -F "\"run_id\":\"$1\"" | jq -rR --arg r "$1" '
    fromjson? // empty | select(.run_id==$r and .verb!="fallback" and (.model//"")!="")
    | [(.lane // .provider // ""), .model, (.task_class // "")] | @tsv' 2>/dev/null | tail -n 1)"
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

# _verdict_job <job-id> <check-rc> <head-sha> <check-output> <gate-rc>: a finished job's check, from
# the done contract or `land`. Both may run many times, so <job>/verdict keeps the last one:
#   same result again, or a different head -> no new row (later commits are not this worker's);
#   same head, other result (a flaky check) -> a new row, and the fold keeps the newest per run_id.
_verdict_job() {
  local jid="${1:-}" crc="${2:-}" head="${3:-}" out="${4:-}" gate="${5:-0}" m oc jd row seen="" seen_head=""
  jd="$OSRC_JOBS/$jid"
  [ -n "$jid" ] && [ -n "$head" ] && [ -d "$jd" ] && have jq || return 0
  m="$(_verdict_outcome "$crc" "$out")" || return 0
  oc="${m%%$'\t'*}"
  [ "$oc" != passed ] || [ "$gate" = 0 ] || return 0   # the check passed but the gate refused the tree
  if [ -f "$jd/verdict" ]; then
    read -r seen seen_head 2>/dev/null < "$jd/verdict" || true
    [ "$seen" = "$oc" ] || [ "$seen_head" != "$head" ] && return 0
  fi
  # The job's own ending row already carries lane, model, class and repo. Not there yet: a later check records it.
  local -a files=(); local f
  while IFS= read -r f; do [ -n "$f" ] && files+=("$f"); done < <(_outcomes_files | tail -n 2)
  [ "${#files[@]}" -gt 0 ] || return 0
  row="$(grep -hF "\"run_id\":\"$jid\"" "${files[@]}" 2>/dev/null | jq -rR 'fromjson? // empty
    | select((.model//"")!="") | [.lane,.model,(.task_class//""),(.repo_key//"")] | @tsv' 2>/dev/null | tail -n 1)"
  [ -n "$row" ] || return 0
  local lane model tc rk
  lane="${row%%$'\t'*}"; row="${row#*$'\t'}"; model="${row%%$'\t'*}"; row="${row#*$'\t'}"; tc="${row%%$'\t'*}"; rk="${row#*$'\t'}"
  ( umask 077; printf '%s %s\n' "$oc" "$head" > "$jd/verdict" ) 2>/dev/null || return 0   # unmarked would repeat forever
  record_outcome "$oc" "${m#*$'\t'}" "" "$jid" "$lane" "$model" "$tc" "$rk" || true
  return 0
}

# _verdict_gate <job-id> <gate-rc>: _verdict_job from the ship gate's own fields (factory-land.sh _FG_*).
_verdict_gate() { _verdict_job "${1:-}" "${_FG_CHECK_RC:-}" "${_FG_HEAD:-}" "${_FG_OUT:-}" "${2:-1}"; }

# _history_fold <category> <repo-key> <outcome-file>... -> the scorer's history rows:
#   H|lane|mult|n_eff|passed_eff|scope|provider failures (24h)
#   HM|lane|model|mult|n_eff|passed_eff|scope     only with >=3 results for that model on that lane
# Shrinks toward a neutral 0.70 (K=8), 60-day half-life, 90-day window, clamped to +/-20%. No history
# means 1.00. This repo's results win over all repos once there are 3 fresh ones. One malformed line
# never kills the fold, and a run counts once: its newest verdict.
_history_fold() {
  local cat="$1" rk="$2"; shift 2
  jq -rR --arg cat "$cat" --arg rk "$rk" --arg learn "${OSRC_LEARN_REVERTS:-0}" '
    fromjson? // empty
    | select(.survival_sha == null or $learn=="1")
    | select(.event=="outcome" and .task_class==$cat and (.lane|type)=="string"
           and (.outcome=="passed" or .outcome=="failed" or .outcome=="reverted" or .outcome=="blocked"))
    | (try (.ts|fromdateiso8601) catch null) as $t | select($t != null)
    | ((now - $t) / 86400) as $age | select($age <= 90)
    | [ .lane, (if .repo_key==$rk then 1 else 0 end), (if $age<0 then 0 else $age end),
        (if .outcome=="passed" then 1 else 0 end), .outcome, (.reason//""|tostring), (.model//""|tostring), (.run_id//""|tostring), (.survival_sha // "") ]
    | @tsv' "$@" 2>/dev/null | awk -F'\t' '
    function add(k,r,w,p){ tw[k]+=w; tp[k]+=w*p; tc[k]++; if(r==1){ rw[k]+=w; rp[k]+=w*p; rc[k]++ } }
    function fold(k,   K,prior,m){ K=8; prior=0.70
      if(rc[k]>=3 && rw[k]>=2.5){ n=rw[k]; s=rp[k]; sc="repo" } else { n=tw[k]; s=tp[k]; sc="global" }
      m=((K*prior)+s)/(prior*(K+n)); if(m<0.80)m=0.80; if(m>1.20)m=1.20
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
      for(l in lanes) if(tw[l]>0) printf "H|%s|%s|%d\n",l,fold(l),bf[l]+0; else printf "H|%s|1.00|0.00|0.00|none|%d\n",l,bf[l]+0
      for(k in models) if(tc[k]>=3){ result=fold(k)
        printf "HM|%s|%s%s\n",k,result,((sc=="repo"?local_rev[k]:rev[k])>0?"|revert":"") } }'
}

# _history_pick <rows> <lane> <resolved-model> -> "mult|n_eff|passed_eff|scope" as the scorer used it.
_history_pick() {
  printf '%s\n' "$1" | awk -F'|' -v l="$2" -v m="${3%@*}" '
    $1=="HM" && $2==l && $3==m { hm=$4"|"$5"|"$6"|"$7" (this model)" }
    $1=="H"  && $2==l { h=$3"|"$4"|"$5"|"$6 }
    END{ print (hm!="")?hm:((h!="")?h:"1.00|0.00|0.00|none") }'
}
