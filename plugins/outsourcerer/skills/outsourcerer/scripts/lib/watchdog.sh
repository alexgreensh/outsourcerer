# lib/watchdog.sh: the job watchdog (_supervise) and its first-model-output proof.
# Moved verbatim out of outsourcerer.sh (size rule: that file may only shrink). Sourced by the
# lib loader; defines functions only, no side effects at load time.


# Positive initialization proof for the supervisor. A line is accepted only
# when it can be real agent/model output: semantic progress, a structured
# assistant/model event, or non-empty plain model text. Launcher disclosure,
# tier banners (for every tier), and stderr diagnostics never initialize a job.
_delegate_has_model_output() { # <out.log> <progress>
  local log="$1" progress="${2:-}"
  local dir; dir="$(dirname "$log")"
  [ -s "$progress" ] && [ -n "$(_job_marker "$dir" name "$progress")" ] && return 0
  [ -f "$log" ] || return 1
  if grep -aqF 'OSRC::' "$log" && [ -n "$(_job_marker "$dir" name "$log")" ]; then return 0; fi
  awk '
    /^[[:space:]]*$/ { next }
    # POSITIVE 2: explicit assistant role provenance
    /"role"[[:space:]]*:[[:space:]]*"assistant"/ { found=1; exit }
    # POSITIVE 3: real token/content stream event TYPES (NOT bare "message", NOT lifecycle)
    /"type"[[:space:]]*:[[:space:]]*"(content_block_delta|content_block_start|output_text|output_text_delta|assistant_message|agent_message|model_output|item\.completed)"/ { found=1; exit }
    /OSRC::/ { next }
    /^>>>[[:space:]]/ { next }
    /^[[:space:]]*tier=[^,[:space:]]+([,[:space:]]|$)/ { next }
    /^[[:space:]]*(ERROR|ERR|FATAL|WARN|WARNING)(:|[[:space:]])/ { next }
    /^[[:space:]]*\[[^]]*(ERROR|ERR|FATAL|WARN|WARNING)[^]]*\]/ { next }
    # Short status lines and retry churn are not model output.
    /^[[:space:]]*(Connecting|connecting|Connection|Reconnecting|Retrying|Waiting|Resuming|Authenticating|Authenticated|Connected)([.[:space:]:]|$)/ { next }
    /^[[:space:]]*(Loading|Starting|Initializing|Initialized|Warming|Ready|Preparing|Spawning|Launching)([.[:space:]:]|$)/ && (length($0) < 120 || tolower($0) ~ /attempt[[:space:]]+[0-9]+[[:space:]]*(of[[:space:]]*|\/)[[:space:]]*[0-9]+|backoff[[:space:]]+[0-9]+s|will keep trying|^[[:space:]]*starting[[:space:]]+mcp[[:space:]]+server([[:space:]:]|$)/) { next }
    # hook/tool/session lifecycle lines
    /^[[:space:]]*(Hook|Tool|SessionStart|SessionEnd|PreToolUse|PostToolUse|UserPromptSubmit|Notification|Stop|SubagentStop|PreCompact)(:|[[:space:]])/ { next }
    # generic "Word:" log-prefix (SessionStart: , Foo: ) and [bracketed] log prefixes
    /^[[:space:]]*[A-Za-z][A-Za-z0-9_-]*:[[:space:]]/ { next }
    /^[[:space:]]*\[[^]]*\][[:space:]]*/ { next }
    # spinner glyphs
    /^[[:space:]]*[|\\\/⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏-][[:space:]]*$/ { next }
    # any JSON/structural line that did NOT match the assistant-provenance positives above: NOT output
    /^[[:space:]]*[\{\[]/ { next }
    # Interactive agy workspace trust prompt is a pre-init gate, not model output.
    {
      _c=$0; gsub(/\033\[[0-9;]*[A-Za-z]/,"",_c); gsub(/\r/,"",_c)
      if (tolower(_c) ~ /^[[:space:]]*([?>*-][[:space:]]+)?trust[[:space:]]+this[[:space:]]+folder/) next
    }
    # POSITIVE 4 (last resort): substantive assistant PLAINTEXT — must contain a real
    # alpha word of >=3 letters AND total alpha>=16, after passing every denylist above.
    {
      alpha=$0; gsub(/[^A-Za-z]/,"",alpha)
      if (length(alpha) >= 16 && $0 ~ /[A-Za-z]{3,}/) { found=1; exit }
      next
    }
    END { exit(found ? 0 : 1) }
  ' "$log" 2>/dev/null
}

# _printmode_rejected <log> <lines> -> 0 when devin's own rejection line is in the last <lines> lines.
# A line that starts with { is an event from Codex or Claude: it quotes files and commands the worker
# read, so the words in it prove nothing. The tail is captured first, because under pipefail a
# `tail | grep -q` on long lines ends in SIGPIPE and reads as a miss.
_printmode_rejected() {
  local scan; scan="$(tail -n "$2" "$1" 2>/dev/null | LC_ALL=C sed '/^[[:space:]]*{/d')"
  grep -aqF "$(_printmode_needle)" <<<"$scan"
}

# _stall_floor <provider> <lane>: widens the caller's $warn, $kill and $hard on lanes that print only at the end.
# Devin's print mode and agy -p write nothing while the model answers, up to about 1600 s on hard tasks, so the
# tier window would stop a healthy job. The floor never lowers a window; $hard stays the real backstop.
# Overrides: OSRC_DEVIN_STALL_KILL, OSRC_AGY_STALL_KILL (longer than the wait agy itself is given). 0 = no floor.
_stall_floor() {
  local floor
  if _is_agy_lane "$2"; then floor="${OSRC_AGY_STALL_KILL:-1900}"
  elif [ "$1" = devin ] || [ "$2" = dv ]; then floor="${OSRC_DEVIN_STALL_KILL:-2700}"
  else return 0; fi
  case "$floor" in ''|*[!0-9]*) floor=1900 ;; esac
  [ "$floor" -eq 0 ] || [ "$kill" -ge "$floor" ] || kill="$floor"
  # Quiet is normal here for a while, so half the window passes before the job reads as stalled.
  [ "$floor" -eq 0 ] || [ "${warn:-0}" -ge $((floor / 2)) ] || warn=$((floor / 2))
  [ "$hard" -ge "$kill" ] || hard="$kill"   # the hard cap must never sit below the stall floor
}

# _is_agy_lane <lane> -> 0 when the lane is the headless Antigravity (agy / gmnative) lane.
_is_agy_lane() {
  case "$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')" in
    gm|gmnative|agy|antigravity|gemini) return 0 ;;
    *) return 1 ;;
  esac
}

# _agy_trust_prompt_needle -> assembled at runtime so this source file never triggers itself.
_agy_trust_prompt_needle() { printf '%s%s' 'Trust this ' 'folder'; }

# _agy_fs_activity <job-dir> <job-cwd> -> 0 when any file newer than .fsmark exists in the
# worktree/cwd or in the job directory (excluding supervisor-owned metadata files).
_agy_fs_activity() {
  local jd="$1" jcwd="${2:-}" hit=""
  [ -f "$jd/.fsmark" ] || return 1
  if [ -n "$jcwd" ] && [ -d "$jcwd" ]; then
    hit="$(find "$jcwd" -maxdepth "${OSRC_FS_PROGRESS_DEPTH:-3}" \
             \( -name .git -o -name node_modules -o -name .venv -o -name target -o -name dist \) -prune -o \
             -type f -newer "$jd/.fsmark" -print 2>/dev/null | head -1)"
    [ -n "$hit" ] && return 0
  fi
  if [ -d "$jd" ]; then
    hit="$(find "$jd" -maxdepth 2 -type f -newer "$jd/.fsmark" \
             ! -name 'out.log' ! -name 'status' ! -name 'pid' ! -name 'pgid' \
             ! -name '*pid_start' ! -name '*pid_start.utc' ! -name 'supervisor_pid' \
             ! -name 'meta.json' ! -name 'meta.json.tmp' ! -name 'reason' ! -name 'exit' \
             ! -name 'progress' ! -name '.fsmark' ! -name '.startmark' \
             ! -name 'nowrite_age' ! -name 'children' ! -name 'children.*' ! -name 'started_at' ! -name 'lockwait' \
             ! -name 'worktree.json' ! -name 'last.txt' ! -name 'agy-staged-home' ! -name 'agy.log' -print 2>/dev/null | head -1)"
    [ -n "$hit" ] && return 0
  fi
  return 1
}

# _supervise <job-dir> <stall_warn> <stall_kill> <hard_timeout> -- <cmd...>
# Byte-growth watchdog + OSRC:: semantic layer + exit contract (0 done / 2 done? / 3 blocked /
# 124 timeout / 125 wedged / other = delegate rc).
declare -F _osrc_strays_kill >/dev/null || _osrc_strays_kill() { _kill_job "$1" "$2"; }   # lib/strays.sh has the full one; a half-finished update must still stop its jobs
_supervise() {
  local rc=0 _ran=1
  _supervise_run "$@" || rc=$?
  # Canceled or refused before the worker existed: it used no tokens, which is not the same as "usage unknown".
  [ "$_ran" = 1 ] || : > "$1/never-started" || _ran=1
  if [ "$_ran" = 1 ] && [ -f "$1/tokencap.json" ]; then _token_finalize "$1"; fi
  _osrc_slots_release "$1"
  if [ -f "$1/team.json" ]; then
    _team_record finish "${1##*/}"
    if [ "$(_osrc_cashcap_get "$1" .applied)" = true ]; then _osrc_cashcap_spent "$1" >/dev/null; fi
  fi
  return "$rc"
}
_supervise_run() {
  local jd="$1" warn="$2" kill_after="$3" hard="$4"; shift 4
  _ran=0
  [ "${1:-}" = "--" ] && shift
  # Job dir private, out.log restricted. The job dir usually already exists (the launcher claimed
  # it); _mkdir_private treats that as success and re-applies the mode either way. 600 out.log
  # because it can contain tool output. The chmod is best-effort for the same reason as the
  # directory mode: a filesystem without permission bits cannot be made to express one.
  _mkdir_private "$jd"
  if [ -n "${OSRC_MARK:-}" ]; then
    printf '%s\n' "$OSRC_MARK" > "$jd/mark" || { echo failed > "$jd/status"; return 1; }
  fi
  : > "$jd/out.log"; chmod 600 "$jd/out.log" 2>/dev/null || true
  # One cap for the whole machine (lib/job_slots.sh): may wait here, before the clock of this job starts.
  _osrc_slots_wait "$jd" || true
  # Before `running`, never after: a reader that sees `running` must find a live process on record. It starts
  # a few programs, so the cancel check comes after it, right next to the line that says `running`.
  _osrc_supervisor_record "$jd"
  if _osrc_cancel_wins "$jd"; then return 130; fi
  echo running > "$jd/status"
  if _osrc_cancel_wins "$jd"; then return 130; fi   # a cancel between those two lines was just overwritten
  # Launch the delegate as its OWN process-group leader so a wedged descendant that
  # re-parents to PID 1 when its parent dies can still be reached by `kill -- -PGID`.
  # The ppid tree walk alone misses exactly that case: a grandchild immune to SIGTERM
  # survives the TERM pass, its parent dies on TERM, it re-parents out of the tree, and
  # the KILL pass's re-snapshot never re-discovers it — so it keeps its inherited
  # socket/file and the stall-kill floor never reaps (incident: devin acp held an
  # ESTABLISHED TCP to the model backend 8.7x past the 1800s floor). PGID membership does
  # not change on reparenting, so a negative-PGID kill reaches it wherever it lands.
  # `set -m` makes a backgrounded job a group leader portably — macOS ships no `setsid` —
  # and the prior monitor state is restored so job control never leaks into the caller.
  # Same pattern as _fleet_name_model's bounded helper. The PGID is only acted on by
  # _kill_process_group (via _kill_job), which re-validates it is a real group and NOT
  # this shell's own, and falls back to a tree walk when isolation did not take; a
  # mis-recorded value therefore degrades to the old behaviour instead of mis-killing.
  # Per-job cash cap (lib/cashcap.sh): resolve it BEFORE the delegate starts so its prompt carries the wrap-up rule.
  # Fail closed: a cap that cannot be armed (or a missing cashcap lib while a cap is asked for) refuses the job.
  # Every stop below goes through lib/strays.sh. This process may have loaded while an update was half done.
  if [ "${_OSRC_LIBEND_STRAYS:-}" != 1 ]; then
    if _osrc_cancel_wins "$jd"; then return 130; fi
    echo "install-incomplete: lib/strays.sh is not loaded, so this job could not be stopped; reinstall outsourcerer" > "$jd/reason"
    cat "$jd/reason" >&2; echo failed > "$jd/status"; echo 1 > "$jd/exit"; return 1
  fi
  local _ccr=""
  if declare -F _osrc_cashcap_arm >/dev/null; then _osrc_cashcap_arm "$jd" -- "$@" || _ccr="${_OSRC_CC_REFUSED:-the cash cap could not be armed}"
  elif [ -n "${OSRC_CASH_CAP:-}" ] || [ -s "${OSRC_HOME:-/nonexistent}/lane-cash-caps" ]; then _ccr="lib/cashcap.sh is not loaded, so the cash cap cannot be enforced; reinstall outsourcerer"; fi
  if [ -n "$_ccr" ]; then
    if _osrc_cancel_wins "$jd"; then return 130; fi
    printf 'cash-cap-refused: %s\n' "$_ccr" > "$jd/reason" 2>/dev/null || true; echo failed > "$jd/status"; echo 1 > "$jd/exit"
    printf '>>> [cash-cap] job %s refused before launch: %s\n' "${jd##*/}" "$_ccr" >&2; return 1
  fi
  if [ -f "$jd/team.json" ]; then
    if ! _team_arm "$jd"; then
      if _osrc_cancel_wins "$jd"; then return 130; fi
      echo team-policy-refused > "$jd/reason"; echo failed > "$jd/status"; echo 1 > "$jd/exit"; return 1
    fi
    set -- python3 -I "$_OSRC_FACTORY_DIR/lib/team_guard.py" serve "$jd" "$@"
  fi
  local _token_active=0
  if [ -n "${OSRC_CAP_PARENT:-}${OSRC_TOKEN_CAP:-}${OSRC_TOKEN_PLAN:-}" ] || [ -f "$jd/task_ref" ] || [ -s "$OSRC_HOME/lane-token-caps" ]; then
    if ! _token_arm "$jd" "$@" 2>"$jd/.token-check"; then
      if _osrc_cancel_wins "$jd"; then return 130; fi
      printf 'token-cap-refused: %s\n' "$(cat "$jd/.token-check")" > "$jd/reason"
      cat "$jd/reason" >&2
      echo failed > "$jd/status"; echo 1 > "$jd/exit"; return 1
    fi
    if [ "$_token_active" = 1 ]; then
      cat "$jd/.token-check" >&2
      local -x OSRC_FALLBACK=0
    fi
  fi
  if _osrc_cancel_wins "$jd"; then return 130; fi   # the limits above take time: never start a worker that was canceled
  local _mon=0; case "$-" in *m*) _mon=1 ;; esac
  [ "$_mon" = 1 ] || set -m
  _ran=1; rm -f "$jd/pgid" 2>/dev/null   # an earlier run's group is not this one's
  ( OSRC_JOB_DIR="$jd" OSRC_WORKER_ID="${jd##*/}" exec "$@" </dev/null >> "$jd/out.log" 2>&1 ) &
  local pid=$! _pgid="" _shell_pgid=""
  _pgid="$(ps -o pgid= -p "$pid" 2>/dev/null | tr -d ' ')"
  # Already over? Under job control its group has its own number, and whoever it started is still in it.
  [ -n "$_pgid" ] || ! ps -axo pgid= 2>/dev/null | tr -d ' ' | grep -x "$pid" >/dev/null || _pgid="$pid"
  [ "$_mon" = 1 ] || set +m
  case "$_pgid" in ''|*[!0-9]*) _pgid="" ;; esac
  _shell_pgid="$(ps -o pgid= -p "$$" 2>/dev/null | tr -d ' ')"
  case "$_shell_pgid" in ''|*[!0-9]*) _shell_pgid="" ;; esac
  # Record the PGID only when it is a genuine isolated group (>1 and not our own), so the
  # file's presence means "kill this group" and a failed isolation leaves it absent and
  # _kill_job falls back to the tree walk instead of signalling the supervisor's group.
  if [ -n "$_pgid" ] && [ "$_pgid" -gt 1 ] 2>/dev/null && [ "$_pgid" != "$_shell_pgid" ]; then
    printf '%s\n' "$_pgid" > "$jd/pgid" 2>/dev/null || true
  fi
  local t0 last_size=0 last_change now size idle age _jcwd="" _idmt=""
  t0=$(date +%s); last_change=$t0
  rm -f "$jd/pid_start" "$jd/pid_start.utc" 2>/dev/null   # an earlier run's start time would call this new process a stranger
  _osrc_pid_write "$pid" "$jd/pid"
  # Record start time for PID-reuse detection through the one canonical helper (_pid_start_identity).
  # NO epoch fallback (#60): when the read fails the baseline stays UNKNOWN until the first real lstart
  # latches it in the loop below. An epoch placeholder can never equal a real lstart, so the first poll
  # after a transient ps failure would have killed a healthy child as a reused pid. A missing pid_start
  # file reads as "cannot tell" (rc 2) to every other reader, the fail-safe direction.
  local _stime; _stime="$(_pid_start_identity "$pid" 2>/dev/null)" || _stime=""
  [ -n "$_stime" ] && { _osrc_start_utc "$pid" "$jd/pid_start"; printf '%s\n' "$_stime" > "$jd/pid_start"; }
  # Canceled between the check above and the pid record: cancel saw no pid to stop, so stop it here.
  if _osrc_job_cancel_requested "$jd"; then
    _osrc_strays_kill "$jd" "$pid"; wait "$pid" 2>/dev/null; _osrc_job_mark_canceled "$jd"; echo 130 > "$jd/exit"; return 130
  fi
  # Signal trap: kill the delegate tree if the supervisor is signaled.
  trap '_osrc_strays_kill "$jd" "$pid"; _token_finalize "$jd"; _osrc_slots_release "$jd"; printf "interrupted:signal\n" > "$jd/reason" 2>/dev/null || true; echo interrupted > "$jd/status"; exit 130' TERM INT
  if [ -f "$jd/t3-job" ]; then
    trap '_osrc_strays_kill "$jd" "$pid"; _osrc_slots_release "$jd"; printf "T3 watcher interrupted. Use resume %s.\n" "${jd##*/}" > "$jd/progress"; exit 130' TERM INT
  fi
  # Exploration-spiral guard: a mutating verb that reads/greps forever grows the log, so the
  # byte-growth timer never trips. Track WRITES too. First expose "exploring?" so it can be steered;
  # if it then remains both write-free AND output-silent for another bounded window, stop it as a
  # real stall. An observable warning without a terminal bound left jobs running forever.
  # Prefer the verb passed by run_job via env (always in scope at the call site); fall back to
  # meta.json only if it wasn't. Reading it ONLY from meta.json silently disabled the whole
  # exploring? guard for every mutating verb on a host without jq (or on a failed meta write): no
  # jq -> empty verb -> mutating=0 -> guard off. The env carry makes the watchdog jq-independent.
  local verb="${OSRC_JOB_VERB:-}"
  [ -n "$verb" ] || { [ -f "$jd/meta.json" ] && verb="$(jq -r '.verb // ""' "$jd/meta.json" 2>/dev/null)"; }
  [ -f "$jd/meta.json" ] && _jcwd="$(jq -r '.cwd // ""' "$jd/meta.json" 2>/dev/null)"
  [ -n "$_jcwd" ] || _jcwd="$PWD"
  : > "$jd/.fsmark" 2>/dev/null || true
  # Immutable "job started here" marker. .fsmark is RE-stamped on every sign of life, so it can only
  # answer "wrote something recently"; the exploring? guard needs "wrote anything at all, ever",
  # which requires a marker that is never moved.
  : > "$jd/.startmark" 2>/dev/null || true
  local mutating=0; case "$verb" in edit|research|yolo) mutating=1 ;; esac
  # A research job answers in text, so writing no file says nothing about it. The stall limit bounds it.
  local writes_due="$mutating"; [ "$verb" != research ] || writes_due=0
  local nww="${OSRC_NOWRITE_WARN:-180}"
  local nww_kill="${OSRC_NOWRITE_KILL:-$nww}"
  # A silent edit/yolo job with no file writes may need steering. Output growth
  # clears the alert. The optional hard budget still measures time without a file write.
  local nowrite_secs="${OSRC_NOPROGRESS_SECS:-600}" nowrite_kill="${OSRC_NOPROGRESS_KILL_SECS:-0}"
  case "$nowrite_secs" in ''|*[!0-9]*) nowrite_secs=600 ;; esac
  case "$nowrite_kill" in ''|*[!0-9]*) nowrite_kill=0 ;; esac
  # meta.json is the job's own record of its lane, so it wins when it has one; OSRC_JOB_LANE (exported by
  # run_job) is the fallback for hosts without jq or a failed meta write. Preferring the env first would
  # let a stray OSRC_JOB_LANE=dv in the caller's shell give another lane's job the Devin floor.
  local _jlane=""
  [ -f "$jd/meta.json" ] && _jlane="$(jq -r '.lane // ""' "$jd/meta.json" 2>/dev/null)"
  [ -n "$_jlane" ] || _jlane="${OSRC_JOB_LANE:-}"
  local _jmodel=""; [ -f "$jd/meta.json" ] && _jmodel="$(jq -r '.model // ""' "$jd/meta.json" 2>/dev/null)"
  local write_expecting=0; case "$verb" in edit|yolo) write_expecting=1 ;; esac
  _lane_text_only "$_jlane" && write_expecting=0
  [ "$nowrite_secs" -gt 0 ] || write_expecting=0
  # LANE-AWARE NO-WRITE FLOOR (devin, issue #58): the no-write kill's only inputs (out.log growth,
  # _job_made_writes) stay dark during any single long quiet dv command (print mode streams nothing, a
  # test suite's temp files live outside the job cwd), so its small default window pre-empted the
  # widened dv stall window and reaped healthy delegates mid-test-suite. Floor nww_kill up to the
  # stall-kill window, which owns the silence verdict on this lane. WARN/flag clocks are unchanged;
  # a higher user window is never lowered. OSRC_DEVIN_NOWRITE_KILL overrides the floor (0 = off, the
  # pre-fix behaviour); a malformed or oversized value falls back to the stall window rather than silently
  # switching the fix off.
  local _dvfloor="${OSRC_DEVIN_NOWRITE_KILL:-$kill_after}"
  case "$_dvfloor" in ''|*[!0-9]*|??????????*) _dvfloor="$kill_after" ;; esac   # non-numeric or 10+ digits (overflows test's integers): stall window
  # agy prints nothing during a long step either, so it gets the same floor.
  local _quiet=0; if [ "$_jlane" = dv ]; then _quiet=1; elif _is_agy_lane "$_jlane"; then _quiet=1; _dvfloor="$kill_after"; fi
  if [ "$_quiet" = 1 ] && [ "$_dvfloor" -gt 0 ] 2>/dev/null && [ "$nww_kill" -lt "$_dvfloor" ]; then nww_kill="$_dvfloor"; fi
  # A live process is not proof that the delegate reached its first model turn. SessionStart hooks
  # and parked cloud lanes can leave the child alive forever with only our disclosure header in the
  # log. Give initialization its own short, lane-agnostic deadline; after any real delegate output,
  # this arm is permanently disarmed and the existing stall/false-stall logic remains authoritative.
  local noinit="${OSRC_NOINIT_SECS:-150}" initialized=0 qt0="$t0" ni0="$t0" ni_start="$t0" ni_cap dp_seen=0 _dp _dd _ni_last_cpu="" _last_cpu="" _cpu_at=0 _cpu_prev="" _cpu_prev_at=0
  case "$noinit" in ''|*[!0-9]*|??????????*) noinit=150 ;; *) noinit=$((10#$noinit)) ;; esac
  while kill -0 "$pid" 2>/dev/null; do
    # PID-reuse guard: verify the process is still ours.
    local _live_stime; _live_stime="$(_pid_start_identity "$pid" 2>/dev/null || printf '')"
    # Baseline unknown at spawn (#60): latch the first real read and heal pid_start. A pid recycled before
    # the latch is indistinguishable from the child; the stall and hard-timeout arms bound it, late but
    # never falsely.
    [ -n "$_live_stime" ] && [ -z "$_stime" ] && { _stime="$_live_stime"; _osrc_start_utc "$pid" "$jd/pid_start"; printf '%s\n' "$_stime" > "$jd/pid_start" 2>/dev/null || true; }
    if [ -n "$_live_stime" ] && [ "$_live_stime" != "$_stime" ]; then
      echo "[outsourcerer] WARN: PID $pid reused by another process, treating job as dead" >&2
      printf 'interrupted:pid-reuse\n' > "$jd/reason" 2>/dev/null || true; echo interrupted > "$jd/status"; echo 130 > "$jd/exit"; return 130
    fi
    sleep "${OSRC_POLL:-10}"
    # The delegate can FINISH during that sleep. The loop condition is only re-tested at the top, so
    # without this the body goes on to judge a process that has already exited — using an `idle`
    # measured against a delegate that is no longer there. A job that went quiet and then completed
    # gets killed post-mortem and reported `wedged` instead of `done`. Break and let the normal
    # `wait` + OSRC:: classification below decide what actually happened.
    kill -0 "$pid" 2>/dev/null || break
    _osrc_strays_note "$jd" "$pid"   # lib/strays.sh
    _choice_tick "$jd"
    now=$(date +%s)
    # Time frozen by the disk policy (lib/disk_policy.sh) is not the job's: shift every clock past it.
    _dp="$(_osrc_disk_paused_secs "$jd" 2>/dev/null)"; case "$_dp" in ''|*[!0-9]*) _dp=0 ;; esac
    [ "$_dp" -gt "$dp_seen" ] && { _dd=$(( _dp - dp_seen )); dp_seen=$_dp; t0=$((t0+_dd)); qt0=$((qt0+_dd)); ni0=$((ni0+_dd)); ni_start=$((ni_start+_dd)); last_change=$((last_change+_dd)); _cpu_at=$((_cpu_at+_dd)); _cpu_prev_at=$((_cpu_prev_at+_dd)); }
    size=$(wc -c < "$jd/out.log" 2>/dev/null || echo 0)
    # L7 add-on: per-lane usage cap on every supervise poll. A lane that crosses its cap gets ONE
    # EVENT limit + wrap-up NEXT (deduped per job+spec inside _osrc_cap_poll); the job is never
    # killed for it — "no new work" is enforced by the session-send gate and the pre-launch gate.
    _osrc_cap_poll "$(basename "$jd")" "$_jlane" "$_jmodel"
    # Killing this CLI cannot stop T3. Request a stop at the deadline and keep observing.
    if [ "$_jlane" = t3 ] && [ -s "$jd/t3.json" ]; then _t3_tick "$jd" "$hard" "$((now - t0))"; continue; fi
    # Cash cap: 80% warns once, 100% asks for a wrap-up note, then parks the job (rc 3, status blocked).
    if [ "$_token_active" = 1 ]; then _token_poll "$jd" "$pid" || return $?; fi
    if declare -F _osrc_cashcap_poll >/dev/null; then _osrc_cashcap_poll "$jd" "$pid" || return $?; fi
    if [ "$size" -gt "$last_size" ]; then
      last_size=$size; last_change=$now
      _job_marker "$jd" > "$jd/progress"
      case "$(cat "$jd/status" 2>/dev/null)" in
        stalled?) echo running > "$jd/status" ;;
        # A WRITE clears exploring? for edit/yolo (their deliverable IS a file write, so a write-free
        # spiral must stay flagged). But `research` is a read/tool-exec verb whose deliverable is its
        # OUTPUT, not a file — so for research, fresh output (we are inside the size>last_size branch)
        # is real progress and clears the flag, exactly as a write would. Without this a healthy
        # write-free research job stayed stuck on exploring? and was primed for the kill arm below.
        exploring?) { [ "$verb" = "research" ] || _job_made_writes "$jd" "$_jcwd"; } && echo running > "$jd/status" ;;
        no-progress-writes) echo running > "$jd/status" ;;
      esac
    fi
    # A Devin dispatch queued on the skills-home grant lock (lockwait present) has not started its
    # delegate yet: the soft clocks (no-init, no-write, stall) start once it holds the lock. Honored
    # only before the delegate's first output, so a lockwait file left behind (or written by the
    # delegate itself) cannot disarm a running job; the hard timeout always counts from launch (t0).
    # The queue wait has its own bound (OSRC_DEVIN_LOCK_WAIT_MAX) and its log line names the holder.
    [ "$initialized" = "0" ] && [ -f "$jd/lockwait" ] && { qt0=$now; last_change=$now; ni0=$now; ni_start=$now; }
    idle=$(( now - last_change )); age=$(( now - qt0 ))
    # Require positive proof of a model/agent turn. Byte growth alone includes
    # launcher headers, blank lines, stderr diagnostics, and every tier banner.
    if [ "$initialized" = "0" ] && _delegate_has_model_output "$jd/out.log" "$jd/progress"; then
      initialized=1
    elif [ "$initialized" = "0" ] && [ "$_jlane" = "dv" ] && [ "${OSRC_DEVIN_LIVENESS:-1}" = "1" ] && _idmt="$(_devin_live_mtime "$pid")" && [ -n "$_idmt" ] && [ "$_idmt" -gt "$ni_start" ] && [ "$_idmt" -le "$(date +%s)" ]; then
      # A still-warm log at the cap hands off to the stall and hard-timeout checks.
      ni_cap=$(( ni_start + 4 * noinit ))
      if [ "$now" -ge "$ni_cap" ] && [ $(( now - _idmt )) -lt "$noinit" ]; then
        initialized=1
      elif [ "$_idmt" -gt "$ni0" ]; then
        ni0="$_idmt"
      fi
    elif [ "$initialized" = "0" ] && _is_agy_lane "$_jlane" && [ "${OSRC_AGY_LIVENESS:-1}" = "1" ]; then
      # Headless agy prints nothing until completion; judge startup liveness by worktree/job-dir
      # file writes or process-tree CPU progress rather than stdout output.
      local _agy_alive=0
      if _agy_fs_activity "$jd" "$_jcwd"; then
        _agy_alive=1
        : > "$jd/.fsmark" 2>/dev/null || true
      fi
      if [ "$_agy_alive" = "0" ] && [ "${OSRC_CPU_LIVENESS:-1}" = "1" ]; then
        local _acpu; _acpu="$(_tree_cpu_centis "$pid")"
        if [ -n "$_acpu" ]; then
          if [ -z "$_ni_last_cpu" ]; then
            _ni_last_cpu="$_acpu"
          elif [ "$_acpu" -gt "$(( _ni_last_cpu + ${OSRC_CPU_LIVENESS_MIN:-5} ))" ]; then
            _agy_alive=1
            _ni_last_cpu="$_acpu"
          fi
        fi
      fi
      if [ "$_agy_alive" = "1" ]; then
        ni_cap=$(( ni_start + 4 * noinit ))
        [ "$now" -ge "$ni_cap" ] && initialized=1
        ni0="$now"; last_change="$now"; idle=0
        [ "$(cat "$jd/status" 2>/dev/null)" = "stalled?" ] && echo running > "$jd/status"
      fi
    fi
    # Headless agy trust-prompt fast-fail: only while uninitialized, and only when the last
    # non-blank line of out.log is the workspace trust prompt itself (so prose mentioning the
    # phrase in model output never trips it).
    if [ "$initialized" = "0" ] && _is_agy_lane "$_jlane" && [ "$(cat "$jd/status" 2>/dev/null)" != "permission-blocked" ]; then
      local _tp_esc _tp_last
      _tp_esc="$(printf '\033')"
      _tp_last="$(tail -n "${OSRC_PRINTMODE_TAIL:-25}" "$jd/out.log" 2>/dev/null \
        | LC_ALL=C sed -E "s/${_tp_esc}\\[[0-9;]*[A-Za-z]//g" \
        | tr -d '\r' \
        | awk 'NF { last = $0 } END { print last }')"
      if [ -n "$_tp_last" ] && printf '%s\n' "$_tp_last" | grep -aqiE "^[[:space:]]*([?>*-][[:space:]]+)?$(_agy_trust_prompt_needle)"; then
        printf 'permission-blocked:agy-trust-prompt\n' > "$jd/reason" 2>/dev/null || true
        echo "permission-blocked" > "$jd/status"
        echo "[outsourcerer] ABORT job $(basename "$jd"): agy prompted to trust the workspace in headless mode — a headless delegate cannot answer an interactive trust prompt. Pre-trust the workspace via --settings trustedWorkspaces (or unset OSRC_AGY_NO_TRUST)." >&2
        _osrc_strays_kill "$jd" "$pid"; echo 3 > "$jd/exit"; return 3
      fi
    fi
    if [ "$initialized" = "0" ] && [ $(( now - ni0 )) -ge "$noinit" ]; then
      local _noinit_reason
      _noinit_reason="no-init: delegate never started after $(( now - ni_start ))s (likely a hung SessionStart hook cold-start or parked lane) — retry, or run as a session to watch it boot"
      printf '%s\n' "$_noinit_reason" > "$jd/reason" 2>/dev/null || true
      echo wedged > "$jd/status"
      echo "[outsourcerer] job $(basename "$jd"): $_noinit_reason" >&2
      _osrc_strays_kill "$jd" "$pid"; echo 125 > "$jd/exit"; return 125
    fi
    if [ "$writes_due" = "1" ] && [ "$age" -ge "$nww" ] && [ "$(cat "$jd/status" 2>/dev/null)" = "running" ]; then
      _job_made_writes "$jd" "$_jcwd" || {
        echo "exploring?" > "$jd/status"
        echo "[outsourcerer] WARN job $(basename "$jd"): ${age}s on a mutating verb ($verb) with ZERO file writes — likely exploring, not producing. It will be stopped after ${nww_kill}s with no writes and no output growth. Only an actual FILE WRITE clears this (progress output alone does not) — give it a tighter 'write file X now' target, or re-run read-only work under 'run'/'explore', which is not subject to this guard." >&2; }
    fi
    # ZERO-WRITE WATCHDOG arm (see the setup comment above). Order: clear-on-write first, so a job that
    # wrote a file while SILENT (no log growth, so the growth-branch clear above never ran) is not
    # left flagged; then flag; then the opt-in bound. `age` is the no-write age: .startmark is stamped
    # at t0 and a qualifying write is exactly what clears the state, so while flagged the two coincide.
    if [ "$write_expecting" = "1" ] && [ "$(cat "$jd/status" 2>/dev/null)" = "no-progress-writes" ] \
       && _job_made_writes "$jd" "$_jcwd"; then
      echo running > "$jd/status"
      echo "[outsourcerer] job $(basename "$jd"): first file write landed after ${age}s — no-progress-writes cleared." >&2
    fi
    if [ "$write_expecting" = "1" ] && [ "$idle" -ge "$nowrite_secs" ] && [ "$age" -ge "$nowrite_secs" ]; then
      case "$(cat "$jd/status" 2>/dev/null)" in
        running|exploring?)
          if ! _job_made_writes "$jd" "$_jcwd"; then
            echo "no-progress-writes" > "$jd/status"
            printf '%s\n' "$age" > "$jd/nowrite_age" 2>/dev/null || true
            if [ "$nowrite_kill" -gt 0 ]; then
              echo "[outsourcerer] WARN job $(basename "$jd"): no output for ${idle}s and no file writes in ${age}s on $verb. State: no-progress-writes. It will be stopped at ${nowrite_kill}s if still write-free (OSRC_NOPROGRESS_KILL_SECS). Steer it to a concrete 'write file X now' target, swap the model, or cancel it." >&2
            else
              echo "[outsourcerer] WARN job $(basename "$jd"): no output for ${idle}s and no file writes in ${age}s on $verb. State: no-progress-writes. Not killing it (set OSRC_NOPROGRESS_KILL_SECS to bound this); steer it to a concrete 'write file X now' target, swap the model, or cancel it." >&2
            fi
          fi ;;
      esac
    fi
    if [ "$write_expecting" = "1" ] && [ "$nowrite_kill" -gt 0 ] && [ "$age" -ge "$nowrite_kill" ] \
       && [ "$age" -ge "$nowrite_secs" ] \
       && ! _job_made_writes "$jd" "$_jcwd"; then
      printf 'no-progress-writes-timeout:%ss\n' "$age" > "$jd/reason" 2>/dev/null || true
      echo wedged > "$jd/status"
      echo "[outsourcerer] job $(basename "$jd") stayed alive for ${age}s with ZERO file writes on a write-expecting verb ($verb); stopped at the OSRC_NOPROGRESS_KILL_SECS=${nowrite_kill}s bound. Re-run with a tighter write target or a different model." >&2
      _osrc_strays_kill "$jd" "$pid"; echo 125 > "$jd/exit"; return 125
    fi
    # Once marked exploring, a fresh output line buys the delegate another exploration window, but
    # neither reading nor an old warning can keep it alive forever. The same content check used for
    # the warning proves it has still made no write before applying the real stall-kill. The same
    # silence bound applies once the job has moved on to no-progress-writes (a superset state: still
    # write-free), so the new state is never LESS bounded than exploring? was.
    # dv and agy: at a tie with the floored window the stall-kill below owns the silence verdict (issue #58).
    if [ "$writes_due" = "1" ] && [ "$idle" -ge "$nww_kill" ] && { [ "$_quiet" = 0 ] || [ "$nww_kill" -lt "$kill_after" ]; } \
       && { [ "$(cat "$jd/status" 2>/dev/null)" = "exploring?" ] || [ "$(cat "$jd/status" 2>/dev/null)" = "no-progress-writes" ]; } \
       && ! _job_made_writes "$jd" "$_jcwd"; then
      printf 'exploring-timeout\n' > "$jd/reason" 2>/dev/null || true
      echo wedged > "$jd/status"
      echo "[outsourcerer] job $(basename "$jd") stayed in exploring? for ${nww_kill}s with ZERO file writes and no output growth; stopped as stalled. Re-run with a tighter write target if more exploration is genuinely needed." >&2
      _osrc_strays_kill "$jd" "$pid"; echo 125 > "$jd/exit"; return 125
    fi
    # SELF-HEAL backstop (LANE-AGNOSTIC): a mutating job hitting repeated permission/sandbox denials is
    # walled off — headless delegates (claude/codex/devin/local) cannot answer an interactive prompt, so it
    # will spiral forever. Kill it fast with a clear next-step instead. Prevention (mode escalation) handles
    # the known ~/.claude case; this catches any OTHER lane/path that hits the same wall. OSRC_PERM_ABORT=0 disables.
    if [ "$mutating" = "1" ] && [ "${OSRC_PERM_ABORT:-3}" -gt 0 ] && [ "$(cat "$jd/status" 2>/dev/null)" != "permission-blocked" ]; then
      local _pd; _pd="$(_perm_denials "$jd/out.log")"; _pd="${_pd:-0}"
      if [ "$_pd" -ge "${OSRC_PERM_ABORT:-3}" ]; then
        printf 'permission-blocked:denials=%s\n' "$_pd" > "$jd/reason" 2>/dev/null || true
        echo "permission-blocked" > "$jd/status"
        echo "[outsourcerer] ABORT job $(basename "$jd"): $_pd permission/sandbox denials — the delegate is walled off (a protected path or sandbox that can't be auto-approved headless). Re-run with 'yolo' (bypassPermissions), from a different cwd, or with the right sandbox/--add-dir." >&2
        _osrc_strays_kill "$jd" "$pid"; echo 3 > "$jd/exit"; return 3
      fi
    fi
    # DEVIN PRINT-MODE HANG (LANE-AGNOSTIC, immediate): a headless devin (`-p` / print mode) that
    # attempts a tool exec requiring confirmation cannot prompt, so it rejects the tool and then
    # HANGS — it does not exit, it does not retry, it goes silent. This is a hard wall (not a
    # retry spiral), so a single occurrence is a reliable death signal. Without this check the
    # only backstop is the byte-growth stall-kill (default 900s / 15min for capable tier), which
    # wastes a quarter-hour on a process that is already dead-in-the-water. Abort immediately.
    # Observed in the wild: devin finishes its file writes, hits this on a final validation/commit
    # command, hangs for hours until an external reaper kills the shell with an ambiguous status.
    # OSRC_NO_PRINTMODE_ABORT=1 disables (escape hatch for lanes that recover from print-mode rejects).
    #
    # Match devin's ACTUAL emission of the rejection, not the bare phrase: the phrase can appear in
    # ordinary delegate output (a delegate that reads/echoes source, greps a log, or summarizes an
    # error), and a bare-substring match there would wrongly abort a healthy job. Two anchors keep it
    # specific to a real hang:
    #   1. Require devin's log-module prefix `chisel::repl::handler:` — echoed prose/code never carries it.
    #   2. Scan only the recent TAIL: a genuine print-mode hang emits the line and then goes silent, so
    #      it sits at the end of the log; an incidental mid-run mention is pushed out of the tail.
    #   3. ASSEMBLE the needle at runtime (_printmode_needle) so this file does not contain it. Both
    #      anchors above miss the one source that matters most: this script itself. The literal used
    #      to sit right here, and a delegate that greps or reads outsourcerer.sh in its final actions
    #      would land it in the tail and abort ITSELF instantly — one occurrence, no threshold, at the
    #      end of a run that had already done all its work.
    #   4. Skip JSON event lines (_printmode_rejected): they carry what a worker read, not what devin logged.
    # If devin's log format ever changes, the check simply no-ops and the 15-min byte-growth stall-kill
    # (still in place) reaps the hang instead — slower, but correct.
    if [ "${OSRC_NO_PRINTMODE_ABORT:-0}" != "1" ] && [ "$(cat "$jd/status" 2>/dev/null)" != "permission-blocked" ]; then
      if _printmode_rejected "$jd/out.log" "${OSRC_PRINTMODE_TAIL:-25}"; then
        printf 'permission-blocked:print-mode-hang\n' > "$jd/reason" 2>/dev/null || true
        echo "permission-blocked" > "$jd/status"
        echo "[outsourcerer] ABORT job $(basename "$jd"): devin print-mode rejected a tool exec that requires confirmation — a headless delegate cannot prompt, so it will hang silently. Re-run with 'yolo' (bypassPermissions), or restructure the prompt so the delegate ends on a file write (move validation/commit/PR creation to the orchestrator)." >&2
        _osrc_strays_kill "$jd" "$pid"; echo 3 > "$jd/exit"; return 3
      fi
    fi
    if [ $(( now - t0 )) -ge "$hard" ]; then
      printf 'hard-timeout:%ss\n' "$hard" > "$jd/reason" 2>/dev/null || true; echo timeout > "$jd/status"; _osrc_strays_kill "$jd" "$pid"; echo 124 > "$jd/exit"; return 124
    fi
    # Before declaring a stall, look for progress the LOG cannot show. A delegate that prints nothing
    # while writing files is working, and killing it is the failure this watchdog causes rather than
    # prevents. The log cannot answer this — a silent delegate emits no tool-call markers either — so
    # ask the filesystem. Bounded and only consulted at the moment of judgement, so healthy jobs never
    # pay for it. OSRC_FS_PROGRESS=0 disables.
    #
    # KNOWN LIMITATION (not solved): this check cannot distinguish the delegate's own writes from
    # any other writer's under the same directory. The orchestrator, a concurrent job, an editor
    # autosave, or any process with write access to the cwd can touch a file newer than .fsmark and
    # extend the stall window as if the delegate were working. A previous round attempted to gate
    # this on the delegate's cumulative CPU (`ps -o time=`) to reject foreign writes, but that was
    # withdrawn: it killed healthy delegates on hosts where `ps` is denied (sandbox/container),
    # failed open on exactly those hosts (restoring unlimited foreign-writer liveness), and a
    # coarse whole-second cumulative CPU reading still killed legitimate low-CPU I/O writers. The
    # hard timeout remains the backstop for a truly wedged run that foreign writes keep propping
    # up. A correct fix needs a bounded renewal budget (cap how many times a foreign write can
    # extend the window) plus an activity counter finer than whole-second cumulative CPU. Until
    # then, this check accepts any filesystem change as liveness -- the same behavior it had before
    # the CPU gate was introduced.
    if [ "$idle" -ge "$warn" ] && [ "${OSRC_FS_PROGRESS:-1}" = "1" ] && [ -n "${_jcwd:-}" ] && [ -d "$_jcwd" ]; then
      if _is_agy_lane "$_jlane"; then
        if _agy_fs_activity "$jd" "$_jcwd"; then
          last_change=$now; idle=0; : > "$jd/.fsmark"
          [ "$(cat "$jd/status" 2>/dev/null)" = "stalled?" ] && echo running > "$jd/status"
        fi
      else
        local _newest
        # `-newer <file>` is POSIX; `-newermt @epoch` is a GNU extension that BSD find silently fails to
        # parse, which would make this check quietly never fire on macOS. Compare against a marker file
        # we re-stamp on every confirmed sign of life instead.
        _newest="$(find "$_jcwd" -maxdepth "${OSRC_FS_PROGRESS_DEPTH:-3}" \
                     \( -name .git -o -name node_modules -o -name .venv -o -name target -o -name dist \) -prune -o \
                     -type f -newer "$jd/.fsmark" -print 2>/dev/null | head -1)"
        if [ -n "$_newest" ]; then
          last_change=$now; idle=0; : > "$jd/.fsmark"
          [ "$(cat "$jd/status" 2>/dev/null)" = "stalled?" ] && echo running > "$jd/status"
        fi
      fi
    fi
    # DEVIN-LANE LIVENESS. The check above asks the filesystem "did the delegate write anything?",
    # which answers nothing for READ-ONLY verbs: `explore`/`research` produce no files by design, so
    # the fallback never fires for exactly the jobs most likely to run long and quiet. Combined with
    # devin's non-streaming print mode (see _devin_live_mtime) that left the watchdog with no signal
    # whatsoever on this lane, and it was reaping healthy delegates on a timer — every wedged job in
    # the local history is a devin one, killed within poll slop of the stall window while its own log
    # showed it still reading files. Ask devin's log directly instead. OSRC_DEVIN_LIVENESS=0 disables.
    if [ "$idle" -ge "$warn" ] && [ "${OSRC_DEVIN_LIVENESS:-1}" = "1" ]; then
      local _dmt
      if _dmt="$(_devin_live_mtime "$pid" work)" && [ -n "$_dmt" ] && [ "$_dmt" -gt "$last_change" ] && [ "$_dmt" -le "$(date +%s)" ]; then
        last_change="$_dmt"; idle=$(( now - last_change ))
        [ "$(cat "$jd/status" 2>/dev/null)" = "stalled?" ] && echo running > "$jd/status"
      fi
    fi
    # PRINT-MODE LIVENESS. Some lanes print nothing until the answer is complete (cursor-agent
    # --output-format text, e.g. a Grok model thinking for minutes), so silence is not a hang
    # (issue #48). A delegate tree still burning CPU is working; a wedged one waiting on a dead
    # socket burns none. The hard cap still bounds a process that spins forever.
    # OSRC_CPU_LIVENESS=0 disables.
    local _cpu_wait=0 _cpu_span _cpu_now=""
    if [ "$idle" -ge "$warn" ] && [ "${OSRC_CPU_LIVENESS:-1}" = "1" ]; then
      local _cpu _cpu_min="${OSRC_CPU_LIVENESS_MIN:-5}"; _cpu="$(_tree_cpu_centis "$pid")"
      # A stuck Devin still ticks (about 0.1% of a core) and Linux counts CPU in whole seconds, so one poll proves
      # nothing there. It has to use 2.5% of a core over a full minute (half the stall window when that is shorter),
      # and the stall kill waits for that minute, or for the next one when the last poll alone shows work.
      if [ "$_jlane" = dv ] && [ -z "${OSRC_CPU_LIVENESS_MIN:-}" ] && [ -n "$_cpu" ]; then
        _cpu_span=$((kill_after / 2)); [ "$_cpu_span" -le 60 ] || _cpu_span=60
        _cpu_now="$_cpu"
        if [ -z "$_last_cpu" ]; then _cpu_wait=1
        elif [ $((now - _cpu_at)) -lt "$_cpu_span" ]; then _cpu=""; _cpu_wait=1
        else
          _cpu_min=$(( (now - _cpu_at) * 5 / 2 ))
          [ -z "$_cpu_prev" ] || [ "$_cpu" -le $(( _cpu_prev + (now - _cpu_prev_at) * 5 / 2 )) ] || _cpu_wait=1
        fi
      fi
      # Non-agy lanes compare against the previous poll, so a delegate must burn more than
      # OSRC_CPU_LIVENESS_MIN within one poll to count as alive; a keepalive timer ticking slowly
      # across the stall window is not work. The agy lane keeps its baseline until the threshold is
      # crossed, because its headless worker computes in short bursts between quiet polls.
      if [ -n "$_cpu" ]; then
        if [ -n "${_last_cpu:-}" ] && [ "$_cpu" -gt "$(( _last_cpu + _cpu_min ))" ]; then
          last_change=$now; idle=0; _last_cpu="$_cpu"; _cpu_at=$now
          [ "$(cat "$jd/status" 2>/dev/null)" = "stalled?" ] && echo running > "$jd/status"
        elif [ -z "${_last_cpu:-}" ] || ! _is_agy_lane "$_jlane"; then
          _last_cpu="$_cpu"; _cpu_at=$now
        fi
      fi
    elif [ "$_jlane" = dv ]; then _last_cpu=""   # each quiet spell is measured from its own start
    fi
    _cpu_prev="$_cpu_now"; _cpu_prev_at=$now
    if [ "$idle" -ge "$kill_after" ] && [ "$_cpu_wait" = 0 ]; then
      # A job that never emitted ANYTHING past the launch banner is a different failure from one that
      # produced work and then went quiet, and it has a different fix. The usual cause is a prompt that
      # told the delegate to stay silent (write to a file, print only at the end) — advice this tool
      # itself gives for output-token exhaustion. Following that advice makes a long job look identical
      # to a hung one, so say which case this is instead of a bare "wedged".
      echo wedged > "$jd/status"
      # "Never spoke" is decided by CONTENT, not by a byte count taken before the child had even
      # written its banner. Our own launcher lines all start with '>>> '; if the log holds nothing
      # else, the delegate contributed nothing and this is the silent-by-instruction case.
      if ! grep -aqv '^>>> ' "$jd/out.log" 2>/dev/null; then
        printf 'silent-delegate\n' > "$jd/reason" 2>/dev/null || true
        echo "[outsourcerer] job $(basename "$jd") produced NO output for ${idle}s and was stopped. It never printed anything past the launch banner, so there was no way to tell work from a hang. If you told the delegate to write to a file and print only at the end, ask it to also emit a periodic 'OSRC::PROGRESS <what it is doing>' line — that is what keeps the watchdog fed. If the work is genuinely long and silent, raise the stall window: OSRC_STALL_KILL=<seconds>." >&2
      else
        # Spoke then went silent: a real stall, not a silent-by-instruction run. Record the cause so
        # `explain`/`status` can show it instead of a bare `wedged` verdict.
        printf 'stall-kill\n' > "$jd/reason" 2>/dev/null || true
      fi
      _osrc_strays_kill "$jd" "$pid"; echo 125 > "$jd/exit"; return 125
    fi
    if [ "$idle" -ge "$warn" ] && [ "$(cat "$jd/status" 2>/dev/null)" = "running" ]; then
      echo "stalled?" > "$jd/status"
      echo "[outsourcerer] WARN job $(basename "$jd"): no output for ${idle}s (kill at ${kill_after}s)" >&2
    fi
  done
  _osrc_strays_note "$jd" "$pid"   # a job can start something and end before the first check
  local rc=0
  wait "$pid" || rc=$?
  if [ -f "$jd/team.json" ] && [ -s "$jd/lead.exit" ]; then rc="$(cat "$jd/lead.exit")"; fi
  if [ "$_jlane" = t3 ] && _t3_pending "$jd"; then
    printf 'T3 disconnected. Use resume %s to reconnect.\n' "${jd##*/}" > "$jd/progress"; return 2
  fi
  _supervise_finish "$jd" "$rc"
}

_supervise_finish() {
  local jd="$1" rc="$2"
  echo "$rc" > "$jd/exit"
  # `cancel` kills the delegate out of band and writes `canceled` as the authoritative terminal state.
  # When the loop above exits on that kill, don't overwrite it with a post-mortem verdict (`failed`/
  # `done?`) — that would misreport a user cancel as a provider failure in the outcome ledger.
  # The marker, not the word: cancel writes the word only after its kill, which this loop can outrun.
  if _osrc_job_cancel_requested "$jd"; then _osrc_job_mark_canceled "$jd"; return "$rc"; fi
  [ "$(cat "$jd/status" 2>/dev/null)" = canceled ] && return "$rc"
  if [ -f "$jd/team.json" ] && [ "$(jq -r .state "$jd/team.json")" = expired ]; then
    echo team-deadline > "$jd/reason"; echo timeout > "$jd/status"; echo 124 > "$jd/exit"; return 124
  fi
  if [ "$rc" != 0 ] && [ -f "$jd/t3-let-go" ]; then
    echo 't3-let-go: unconfirmed, may still be running in T3' > "$jd/reason"; echo failed > "$jd/status"; return "$rc"
  fi
  # The delegate stopped on its own after a cash-cap wrap-up request: that is a park, not a finish.
  if [ "${_token_active:-0}" = 1 ]; then _token_poll "$jd" "" finish || return $?; fi
  if declare -F _osrc_cashcap_finish >/dev/null && _osrc_cashcap_finish "$jd"; then return 3; fi
  # A clean process exit is not a successful delegation when it emitted only launcher/disclosure
  # lines. Use the identical content test as the stall path: those lines begin with `>>> ` and do
  # not constitute a delegate result. This must run before marker/exit-code classification so an
  # empty rc=0 cannot masquerade as done? and an empty nonzero cannot hide its actual cause.
  if ! grep -aqv '^>>> ' "$jd/out.log" 2>/dev/null || { [ "$rc" = 0 ] && _job_no_reply "$jd"; }; then
    printf 'empty-output\n' > "$jd/reason" 2>/dev/null || true
    echo failed > "$jd/status"
    echo "[outsourcerer] job $(basename "$jd") exited without any delegate output beyond launcher/disclosure lines; marking it failed (empty-output). Do not treat this as a result." >&2
    _job_error "$jd" >&2
    [ "$rc" -eq 0 ] && rc=1
    echo "$rc" > "$jd/exit"
    return "$rc"
  fi
  # Classify on the LAST OSRC:: terminal marker, not the FIRST appearance. A delegate that ends with
  # OSRC::DONE is done even if "OSRC::BLOCKED" appeared earlier (e.g. it echoed the protocol
  # instructions, or reconsidered mid-run). Only a final BLOCKED/NEED_INPUT means blocked.
  # ANCHORED to line start. A delegate emits its terminal marker as its own line; the protocol text it
  # was given ("end with OSRC::DONE <summary> or OSRC::BLOCKED <reason>") embeds BOTH markers in one
  # sentence, so a delegate that finishes and then echoes that reminder would be graded on the echo and
  # its completed work reported as blocked. Same class as the print-mode and truncation scans: a
  # signature matched anywhere in a log is one the delegate can forge just by quoting it.
  local last terminal _long
  terminal="$(_job_marker "$jd" terminal)"
  last="${terminal#OSRC::}"; last="OSRC::${last%%[!A-Z_]*}"
  case "$last" in
    OSRC::BLOCKED|OSRC::NEED_INPUT)
      # Persist the delegate's own blocked/need-input text (the bit after the marker) so a bare
      # `blocked` verdict carries its reason. Bounded + best-effort: fall back to a marker token
      # if no trailing text is extractable. The reason file is private to the job dir (600).
      local _btxt
      _btxt="$(printf '%s\n' "$terminal" | sed -E 's/^[^[:space:]]+[[:space:]]*//' | cut -c1-200)"
      [ -n "$_btxt" ] || _btxt='blocked:delegate-marker'
      printf '%s\n' "$_btxt" > "$jd/reason" 2>/dev/null || true
      echo blocked > "$jd/status"   # after its reason: a reader who sees the state finds the question
      return 3 ;;
  esac
  # DEVIN NON-INTERACTIVE REJECT (post-exit). A current devin CLI that rejects a tool call needing
  # confirmation prints _noninteractive_reject_needle, ends the session and exits 0, so without this
  # the job reads as `done?` and nothing says the delegate stopped before its remaining steps (usually
  # the verification run). That is the permission-blocked state. Anchoring mirrors the print-mode
  # check: tail only, devin lane only (another lane quoting the line is not devin stopping), exit-0
  # only (a nonzero child keeps its real code on the exit-nonzero path below), and a delegate that
  # went on to sign OSRC::DONE is taken at its word. The lane comes from meta.json when it exists;
  # meta.json is jq-written, so without jq it is absent -- fall back to the provider env run_job
  # exports or the mapping silently never fires.
  local _jlane=""; [ -f "$jd/meta.json" ] && have jq && _jlane="$(jq -r '(.lane // .provider // "")' "$jd/meta.json" 2>/dev/null)"
  _jlane="${_jlane:-${OUTSOURCERER_PROVIDER:-}}"
  # Normalize the lane token before comparing: the env fallback can carry a case/whitespace
  # variant (an inherited OUTSOURCERER_PROVIDER is not guaranteed jq-clean), and a variant that
  # fails the exact match silently disables the mapping on the very job that needs it.
  _jlane="$(printf '%s' "$_jlane" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
  local _pm_tail="${OSRC_PRINTMODE_TAIL:-25}"; case "$_pm_tail" in ''|*[!0-9]*) _pm_tail=25 ;; esac
  # Strip ANSI CSI before the fixed-string match: a colorized warning styles `warning:` as its
  # own span (ESC[33m ... ESC[0m), which inserts escape bytes INSIDE the needle and makes a
  # contiguous -F needle miss it entirely -- the blocked run then reads as done?. The same
  # strip the down-evidence sanitizer uses.
  local _esc; _esc="$(printf '\033')"
  # The tail is captured before the -q match: log lines are unbounded, so `tail | sed | grep -q`
  # can SIGPIPE the producers on grep's early exit and pipefail turns a real reject into a miss.
  local _pm_scan; _pm_scan="$(tail -n "$_pm_tail" "$jd/out.log" 2>/dev/null | LC_ALL=C sed -E "s/${_esc}\\[[0-9;]*[A-Za-z]//g")"
  if [ "$rc" -eq 0 ] && [ "$last" != "OSRC::DONE" ] && [ "${OSRC_NO_PRINTMODE_ABORT:-0}" != "1" ] \
     && { [ "$_jlane" = "dv" ] || [ "$_jlane" = "devin" ]; } \
     && grep -aqF "$(_noninteractive_reject_needle)" <<<"$_pm_scan"; then
    printf 'permission-blocked:noninteractive-reject\n' > "$jd/reason" 2>/dev/null || true
    echo "permission-blocked" > "$jd/status"
    echo "[outsourcerer] job $(basename "$jd"): devin rejected a tool call that needs confirmation and ended the run (non-interactive mode). Work before that point may have landed; the step it was attempting did not run. Run that step yourself, re-run with 'yolo', or use 'session' when the delegate must run tests." >&2
    echo 3 > "$jd/exit"
    return 3
  fi
  # Output-token exhaustion is a distinct, recoverable failure, but engines report it as a generic
  # non-zero exit with the partial answer still sitting in the log. Left unnamed it reads as "the run
  # broke"; the operator keeps the truncated output and never learns the result was cut, not wrong.
  # Scanned in the TAIL only: a real cut-off is the LAST thing in the log, whereas prose that merely
  # mentions truncation (a delegate discussing an API response, or reading a log containing the phrase)
  # lands mid-run and gets pushed out. Same anchoring discipline as the print-mode detector.
  # Same capture-then-match: a 15-line tail of long log lines can still exceed the pipe buffer,
  # and `tail | grep -q` would then miss a real token-limit cut via producer SIGPIPE (141).
  if [ "$rc" -ne 0 ] && grep -aqiE 'response truncated|max output token limit|finish_reason.*length' <<<"$(tail -n 15 "$jd/out.log" 2>/dev/null)"; then
    printf 'output-token-limit\n' > "$jd/reason" 2>/dev/null || true
    echo failed > "$jd/status"
    echo "[outsourcerer] job $(basename "$jd") hit the model's OUTPUT-TOKEN limit — the answer in out.log is CUT SHORT, not complete. Do not treat it as the result. Re-run split into smaller batches, or tell the delegate to WRITE ITS FINDINGS TO A FILE and end with a short summary instead of printing everything — in that case also ask it to print a periodic 'OSRC::PROGRESS <step>' line, or a long silent run looks identical to a hang and gets stopped." >&2
    return "$rc"
  fi
  if [ "$rc" -ne 0 ]; then
    _long=""; ! declare -F _task_fixed_input >/dev/null || ! _task_fixed_input "$(tail -n 3 "$jd/out.log" 2>/dev/null | tr '[:upper:]' '[:lower:]')" || _long=" context_length_exceeded"
    printf 'exit-nonzero:rc=%s%s\n' "$rc" "$_long" > "$jd/reason" 2>/dev/null || true
    echo failed > "$jd/status"
    return "$rc"
  elif [ "$last" = "OSRC::DONE" ]; then echo done > "$jd/status"; return 0
  else
    printf 'exited-0-without-OSRC-DONE\n' > "$jd/reason" 2>/dev/null || true
    echo "done?" > "$jd/status"
    echo "[outsourcerer] WARN: delegate exited 0 without OSRC::DONE, verify before trusting" >&2
    return 2
  fi
}

# A read-only job is its reply. True when the log holds only our notices and progress lines.
# An edit can finish quietly with its work on disk, so it is never judged here.
_job_no_reply() { # <job dir>
  case "$(jq -r '.verb // ""' "$1/meta.json" 2>/dev/null)" in run|explore|research) ;; *) return 1 ;; esac
  ! grep -aqvE '^(>>> |\[(outsourcerer|keycard)\] |    tier=|OSRC::PROGRESS|[[:space:]]*$)' "$1/out.log" 2>/dev/null
}

# The last line of a failed job, when it is Outsourcerer's own refusal, or the tool Gemini was refused.
# Empty for anything else.
_job_error() { # <job dir>
  if [ "$(cat "$1/reason" 2>/dev/null)" = empty-output ] && declare -F _agy_refused >/dev/null; then
    _agy_refused "$1"; return 0
  fi
  [ -f "$1/exit" ] && [ "$(head -c 4 "$1/exit")" != 0 ] || return 0
  tail -c 2000 "$1/out.log" 2>/dev/null | awk 'NF { l = $0 } END { if (sub(/^ERROR: /, "", l)) print l }'
}
