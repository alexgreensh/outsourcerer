# T3 Code is a local client of a separate server. Killing the client cannot stop a run.
lane_descriptor_t3() {
  printf '%s\n' name=t3 providers=t3 provider_is_lane=yes owns_catalog=yes cli=t3 \
    'cli_missing_hint=T3 Code is not installed (t3 missing from PATH).' \
    gate_fn=_t3_gate ready_fn=_ready_probe_t3 disp=t3 dispatch=delegate_t3 quota_key=t3 \
    cost_class=credits 'cost_disclosure=T3 agent billing unproven, spend consent required' \
    is_cloud=yes fallback_provider=t3 participates_health=yes
}

_t3() { python3 -I "$_OSRC_FACTORY_DIR/lib/t3.py" "$1" "$OSRC_HOME" "${@:2}"; }
_doctor_t3() {
  if ! have t3; then echo '    T3 Code: not installed'
  elif ! have python3; then echo '    T3 Code: python3 required to check the server'
  else echo "    T3 Code: $(_t3 doctor)"; fi
}
_ready_probe_t3() { have t3 && have python3 && [ "$(_t3 doctor)" = ready ] && printf 't3=yolo,unproven-billing'; }
_t3_models() {
  echo 'T3 Code uses the provider instance and model slug shown in T3. Billing is unproven.'
  echo '  --provider t3 yolo -m <provider>/<model> "task"'
}

_t3_validate() {
  [ "${tier:-}" = dangerous ] && [ "${verb:-}" = yolo ] ||
    die "T3 accepts only yolo. Thread start inherits the project default, possibly Full access without a sandbox. The CLI cannot set or verify permissions for run, explore, research or edit."
  local pattern='^[A-Za-z0-9_][A-Za-z0-9_.:-]*/[A-Za-z0-9_][A-Za-z0-9_.:+/-]*$'
  [[ "${MODEL:-}" =~ $pattern ]] || die 'T3 requires -m <provider>/<model>.'
  _exclude_refuse "${MODEL#*/}" T3
  _model_denied "${MODEL#*/}" && die 'The model inside T3 is denied.'
  return 0
}

_t3_gate() {
  have python3 && have jq || die 'T3 jobs require python3 and jq.'
  local ready; ready="$(_t3 doctor)"
  case "$ready" in ready) ;; *) die "T3 Code: $ready" ;; esac
}

# All T3 launches need a job, including a foreground call. Use the normal bg preflight
# and consent binding. A foreground caller follows the same durable job.
_t3_job() {
  local id st
  export OUTSOURCERER_DEPTH="$_ROUTE_ENTRY_DEPTH"
  id="$(cmd_bg "$@")" && [ -n "$id" ] || return 1
  if _autodetach_should t3 "$MODEL" "$(resolve_tier "$MODEL" "")"; then printf '%s\n' "$id"; return; fi
  while :; do
    st="$(_reconcile_status "$id")" || return 1
    _osrc_job_ended "$st" && break
    if [ -s "$OSRC_JOBS/$id/t3.json" ]; then
      case "$(jq -r .phase "$OSRC_JOBS/$id/t3.json")" in
        waiting|stop_requested|uncertain|unknown) _status_line "$id" >&2; return 2 ;;
      esac
    fi
    sleep 1
  done
  cmd_result "$id"; echo
  case "$st" in done) return 0 ;; 'done?') return 2 ;; *) return 1 ;; esac
}

delegate_t3() {
  local jd="${OSRC_JOB_DIR:-}" ttier wrapped
  [ -n "$jd" ] && [ -f "$jd/t3-job" ] || die "T3 needs a supervised job."
  ttier="$(resolve_tier "$MODEL" "${TTIER:-}")"
  wrapped="$(_build_prompt "$MODEL" "${REST[*]}" "$ttier" text)" || die 'Cannot prepare T3 prompt.'
  wrapped="You own this task. Do not delegate through T3, Outsourcerer or any other agent. Do not start subagents or other threads.
$wrapped"
  _secret_scan_text "$wrapped"
  _tier_banner 'T3 Code' "$MODEL" "$ttier" "Project permissions may grant Full access. $(_lane_cost_disclosure t3)"
  printf '%s\n' "$wrapped" | _t3 monitor "$jd" "$MODEL"
}

_t3_summary() {
  local stop=false
  [ ! -e "$1/t3-stop" ] || stop=true
  jq -c --argjson stop "$stop" '{threadId:.id,phase,model,note,steered,question,stopRequested:$stop}' "$1/t3.json" || printf null
}

_t3_pending() {
  [ -s "$1/t3.json" ] || return 1
  ! jq -e '.phase == "checking" or .phase == "failed"' "$1/t3.json" >/dev/null 2>&1
}

_t3_stop() {
  _t3 stop "$1" || return 1
  printf '%s\n' 'T3 stop requested. Press Stop in T3.' > "$1/progress"
  return 1  # cancel only succeeds when stopped
}

# The only way out when T3 can never confirm an ending (thread deleted, server gone for good).
# It ends our job, never the T3 run, so a stop must come first unless T3 is already unreachable.
_t3_let_go() {
  local jd="$1" id="${1##*/}" i
  if [ ! -e "$jd/t3-stop" ]; then
    case "$(jq -r .phase "$jd/t3.json" 2>/dev/null)" in
      unknown|uncertain) ;;
      *) echo "T3 still answers for $id. Run cancel $id and press Stop in T3 first." >&2; return 1 ;;
    esac
  fi
  : > "$jd/t3-let-go" || return 1
  _t3_resume_or_cashcap "$id" >/dev/null 2>&1 || true  # finishes the job here when its watcher is gone
  for i in {1..45}; do
    if _osrc_job_ended "$(cat "$jd/status" 2>/dev/null)"; then
      echo "$id ended ($(cat "$jd/status")). If T3 comes back, check the thread there: it may have kept running."
      return 0
    fi
    sleep 1
  done
  echo "$id is closing. Check status $id." >&2; return 1
}

_t3_tick() {
  if [ "$2" -gt 0 ] && [ "$3" -ge "$2" ] && [ ! -e "$1/t3-stop" ]; then
    _t3_stop "$1" >> "$1/out.log" || true
  fi
}

_t3_attention() {
  local phase
  phase="$(jq -r .phase "$1/t3.json" 2>/dev/null)"
  [ ! -e "$1/t3-stop" ] || phase=stop_requested
  case "$phase" in
    waiting) SV_K=question; SV_D="T3 needs input. See hub waiting or open T3."; SV_NX="$SCRIPT_PATH hub waiting" ;;
    stop_requested) SV_K=stalled; SV_D="Stop requested. Press Stop in T3."; SV_NX="$SCRIPT_PATH cancel ${1##*/} --let-go   # only if T3 or the thread is gone" ;;
    unknown|uncertain) SV_K=stalled; SV_D="$(jq -r .note "$1/t3.json")"; SV_NX="$SCRIPT_PATH resume ${1##*/}" ;;
    *) return 1 ;;
  esac
  SV_OUT=1
}

_t3_resume_or_cashcap() {
  local id="${1:-}" jd="$OSRC_JOBS/${1:-}" st pid rc=0
  case "$id" in ''|.*|*[!A-Za-z0-9._-]*) osrc_cashcap_resume "$@"; return ;; esac
  if [ ! -f "$jd/t3-job" ]; then osrc_cashcap_resume "$@"; return; fi
  [ "$#" = 1 ] && [ ! -L "$jd" ] || die "Use resume <T3 job id>."
  st="$(_reconcile_status "$id")"
  if _osrc_job_ended "$st"; then cmd_result "$id"; return; fi
  for pid in pid supervisor_pid; do
    local p; p="$(cat "$jd/$pid" 2>/dev/null)"
    case "$p" in ''|*[!0-9]*) continue ;; esac
    if kill -0 "$p" 2>/dev/null && _pid_start_file_match "$p" "$jd/${pid}_start"; then
      _status_line "$id"; return
    fi
  done
  [ -s "$jd/t3.json" ] || die "No T3 launch recorded. Check status before starting anything."
  printf 'Following the original T3 thread for %s. No new launch.\n' "$id" >&2
  _t3 monitor "$jd" >> "$jd/out.log" 2>&1 || rc=$?
  _t3_pending "$jd" && { _status_line "$id"; return 2; }
  _osrc_job_ended "$(cat "$jd/status")" && { cmd_result "$id"; return; }
  _supervise_finish "$jd" "$rc"; rc=$?
  _t3_receipt "$jd"
  cmd_result "$id"; return "$rc"
}

_t3_receipt() {
  local jd="$1" id="${1##*/}" m t
  [ -s "$jd/t3.json" ] || return 0
  _osrc_atomic_mkdir "$jd/t3-receipt" || return 0
  m="$(_job_field "$id" .model)"; t="$(_job_field "$id" .tier)"
  OSRC_LEDGER_FORCE=1 OSRC_JOB_DIR="$jd" OSRC_RUN_ID="$id" OSRC_LOOP_RUN_ID="" record_ledger t3 "$m" "$t" yolo "job:$id" "" t3
}

_t3_external() {
  have t3 && have python3 && _t3 external 2>/dev/null || printf '[]\n'
}
