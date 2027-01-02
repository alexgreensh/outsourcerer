#!/usr/bin/env bash
# Join before scratch setup clears the caller's project and reserve settings.
# Nested gate probes always select suites, even when testing an invalid filter.
# Only GitHub Actions skips admission for a full, unfiltered gate.
if [ "${GITHUB_ACTIONS:-}" != true ] && [ "${OSRC_CONFORMANCE_ADMITTED:-}" != 1 ] &&
   [ -z "${OSRC_CONFORMANCE_SUITES:-}" ]; then
  exec env -u OSRC_SOURCED OSRC_CONFORMANCE_ADMITTED=1 "$BASH" "$(dirname "$0")/../outsourcerer.sh" heavy run -- "$BASH" "$0" "$@"
fi
. "$(dirname "${BASH_SOURCE[0]}")/lib_sigint.sh" && _osrc_sigint_restore "$@"; _osrc_sigint_rc=$?   # before any trap or scratch dir
unset OSRC_CONFORMANCE_ADMITTED
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
. "$(dirname "${BASH_SOURCE[0]}")/lib_shards.sh" || exit 1
# sealed-run-requires: nested-sandbox
# conformance.sh — U5: per-lane conformance harness (the don't-ship-blind gate).
#
# TWO layers:
#   STATIC  (always): every Phase-0 security/routing invariant is wired (aggregates the unit tests +
#           cross-checks the source). Fast, deterministic, CI-safe, no cost.
#   LIVE    (opt-in, OSRC_CONFORMANCE_LIVE=1): drives each AVAILABLE lane under the effort x tools x
#           real-repo matrix that exposed every "passed the smoke test, failed the real run" bug —
#           asserts the lane actually runs a tool and honors the exit contract. Skips absent lanes.
#
# Run:  bash conformance.sh            # static gate only
#       OSRC_CONFORMANCE_LIVE=1 bash conformance.sh   # + live lane probes (uses quota/tokens)
#       OSRC_CONFORMANCE_JOBS=1 bash conformance.sh   # suites one at a time (default: up to 4 at once)
#       OSRC_CONFORMANCE_VERBOSE=1 bash conformance.sh # print the tail of any failed suite
#       OSRC_TEST_BASH=/path/to/bash bash conformance.sh # every suite under that bash, symlinked TMPDIR
#       OSRC_CONFORMANCE_SUITES="test_a test_b" bash conformance.sh # only these unit suites
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SRC="$SCRIPT_DIR/../outsourcerer.sh"
[ -f "$SRC" ] || { echo "FAIL: cannot find $SRC"; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

# Sweep stale scratch dirs from crashed runs so they don't accumulate across runs (only inside our tests dir).
if [ -d "$SCRIPT_DIR" ] && [ "$(cd "$SCRIPT_DIR" && pwd)" = "$SCRIPT_DIR" ]; then
  find "$SCRIPT_DIR" -maxdepth 1 -type d \( -name '.test-*' -o -name '.conformance-run-*' \) -exec rm -rf {} + 2>/dev/null
fi

pass=0; fail=0; skip=0
ok()   { echo "PASS: $1"; pass=$((pass+1)); }
bad()  { echo "FAIL: $1"; fail=$((fail+1)); }
note() { echo "SKIP: $1"; skip=$((skip+1)); }

echo "=== STATIC gate: Phase-0 invariants wired ==="

# 1. Every unit test suite is green (aggregate).
# No suite downloads the live model catalog (test_model_catalog.sh switches it on over a fake curl).
. "$(dirname "${BASH_SOURCE[0]}")/clean_env.sh"
export OSRC_MODELS_AUTO_REFRESH=0
# Nor does one read this machine's Codex model list (test_codex_names.sh writes its own).
export OSRC_CODEX_MODELS_CACHE=/nonexistent/models_cache.json
_ALL_SUITES="test_atomic_mkdir_claim test_atomic_lock_paths test_stale_lock_races test_cloud_gate test_no_silent_escalation test_hardening test_escalation_classify \
         test_devin_tls_diagnostics test_devin_printmode_hang test_lane_fallback test_interactive_default test_session_capabilities \
         test_harness_isolation test_autodetach test_advise test_claudex test_copilot \
         test_loops test_job_lifecycle test_output_truncation test_lane_accounting \
         test_selfcontained_hardening test_trusted_lanes test_parity_links test_parity_hermes test_watch_digest \
         test_cc_devin_selfheal test_cloud_gate_coverage test_cost_disclosure \
         test_parser_parity test_resolved_lane test_limits_freshness test_gemini_lane test_watcher \
         test_marker_forgery test_loop_resume test_lane_liveness \
         test_with_injection test_no_phantom_jobs test_model_drift test_model_pin_enforcement test_perm_denial_precision test_devin_liveness test_windows_portability \
         test_devin_alias_resolution test_build_target test_mutation_state_durability test_wake_queue \
         test_heartbeat_ownership test_bearings test_external_sessions test_external_send_opt_in test_session_claims test_session_reply_safety test_obligations test_delivery_reservation test_delivery_queue"
_ALL_SUITES="$_ALL_SUITES test_reverdict_residuals"
_ALL_SUITES="$_ALL_SUITES test_hub_choices test_hub_cards test_hub_answer_wake test_hub_facts test_hub_page"
_ALL_SUITES="$_ALL_SUITES test_session_effort test_detached_output test_launch_watch"
_ALL_SUITES="$_ALL_SUITES test_model_selection_parity"
_ALL_SUITES="$_ALL_SUITES test_windows_drive_script_path"
_ALL_SUITES="$_ALL_SUITES test_winpty_session"
_ALL_SUITES="$_ALL_SUITES test_heartbeat_human"
_ALL_SUITES="$_ALL_SUITES test_opencode_lane test_p56_billing test_p56_r2 test_p56_factory_child"
_ALL_SUITES="$_ALL_SUITES test_t3_lane"
_ALL_SUITES="$_ALL_SUITES test_endpoint_mutation_lock test_relaunch_bookkeeping test_noglob_splitting"
_ALL_SUITES="$_ALL_SUITES test_heartbeat_reclaim"
_ALL_SUITES="$_ALL_SUITES test_heartbeat_election_race"
_ALL_SUITES="$_ALL_SUITES test_devin_org_policy_posture"
_ALL_SUITES="$_ALL_SUITES test_devin_grant_lock_share"
_ALL_SUITES="$_ALL_SUITES test_devin_lock_race"
_ALL_SUITES="$_ALL_SUITES test_mutex_release_race"
_ALL_SUITES="$_ALL_SUITES test_heartbeat_wake_push"
_ALL_SUITES="$_ALL_SUITES test_session_registry_end"
_ALL_SUITES="$_ALL_SUITES test_heartbeat_single_instance"
_ALL_SUITES="$_ALL_SUITES test_cc_model_restore"
_ALL_SUITES="$_ALL_SUITES test_vocab_hygiene"
_ALL_SUITES="$_ALL_SUITES test_tool_bugs_062"
_ALL_SUITES="$_ALL_SUITES test_stderr_capture"
_ALL_SUITES="$_ALL_SUITES test_managed_send"
_ALL_SUITES="$_ALL_SUITES test_supervise"
_ALL_SUITES="$_ALL_SUITES test_worker_mail test_worker_mail_live"
_ALL_SUITES="$_ALL_SUITES test_waitfor test_help_only test_help_and_empty"
_ALL_SUITES="$_ALL_SUITES test_disk_claim_end test_disk_scan test_disk_sweep"
_ALL_SUITES="$_ALL_SUITES test_watchsvc test_watch_main"   # per-user service and main-session prompts
_ALL_SUITES="$_ALL_SUITES test_supervise_lifecycle test_supervise_dedupe test_supervise_lock test_preflight_map"
_ALL_SUITES="$_ALL_SUITES test_stall test_mc_alive"   # stalled lanes + autonudge; Mission Control liveness
_ALL_SUITES="$_ALL_SUITES test_fx_mc2"   # 0.18.0 release gate: one watched rule, card fields, hub liveness, locks, speed
_ALL_SUITES="$_ALL_SUITES test_parity_autoheal"
_ALL_SUITES="$_ALL_SUITES test_pr10_falsestall_before_quota"
_ALL_SUITES="$_ALL_SUITES test_cline_lane"
_ALL_SUITES="$_ALL_SUITES test_skill_bundle"
_ALL_SUITES="$_ALL_SUITES test_gemini_catalog"
_ALL_SUITES="$_ALL_SUITES test_live_models"
_ALL_SUITES="$_ALL_SUITES test_tab_empty_ledger"
_ALL_SUITES="$_ALL_SUITES test_tokenrouter_lane"
_ALL_SUITES="$_ALL_SUITES test_fleet_cc_peers"
_ALL_SUITES="$_ALL_SUITES test_fleet_states"
_ALL_SUITES="$_ALL_SUITES test_proof"
_ALL_SUITES="$_ALL_SUITES test_drive"
_ALL_SUITES="$_ALL_SUITES test_repro"
_ALL_SUITES="$_ALL_SUITES test_proof_default"
_ALL_SUITES="$_ALL_SUITES test_proof_detect"   # proof finds the repo's check by default (lib/proof-detect.sh)
_ALL_SUITES="$_ALL_SUITES test_fleet_names"
_ALL_SUITES="$_ALL_SUITES test_main_sessions"
_ALL_SUITES="$_ALL_SUITES test_devin_free_guard"
_ALL_SUITES="$_ALL_SUITES test_fg_guard_forgery test_fanout_json test_version_gate test_version_parity test_explain"
_ALL_SUITES="$_ALL_SUITES test_tap_statusline"
_ALL_SUITES="$_ALL_SUITES test_detection test_pane_state test_wait test_feature_fixes test_droid_session"
_ALL_SUITES="$_ALL_SUITES test_loop_escalate test_loop_orphans test_second_opinion_agree test_catalog_validation"
_ALL_SUITES="$_ALL_SUITES test_value_router"
_ALL_SUITES="$_ALL_SUITES test_advise_dynamic_pool"
_ALL_SUITES="$_ALL_SUITES test_advise_fixtures"
_ALL_SUITES="$_ALL_SUITES test_bg_provider_after_verb test_bg_piped_task"
_ALL_SUITES="$_ALL_SUITES test_tmux_headless_fallback"
_ALL_SUITES="$_ALL_SUITES test_devin_catalog_free_tier"
_ALL_SUITES="$_ALL_SUITES test_devin_launch_gate"   # gated Devin id == launched id
_ALL_SUITES="$_ALL_SUITES test_devin_probe_strict"  # no-consent probe needs strict Free proof
_ALL_SUITES="$_ALL_SUITES test_launch_sites"        # every launch site names its spend gate
_ALL_SUITES="$_ALL_SUITES test_pane_mark"           # a Devin pick is read from the switch's own redraw
_ALL_SUITES="$_ALL_SUITES test_spend_lib_failclosed" # a missing/truncated spend lib refuses launches
_ALL_SUITES="$_ALL_SUITES test_hermetic_disk_home" # every launch home writes disk-policy settings
_ALL_SUITES="$_ALL_SUITES test_spend_r2"  # live-test round 2: loop/fanout/supervise/receipt/case/factory consent
_ALL_SUITES="$_ALL_SUITES test_spend_attack"        # attack every launch path; assert on launched argv
_ALL_SUITES="$_ALL_SUITES test_remote_review"
_ALL_SUITES="$_ALL_SUITES test_lane_recovery"
_ALL_SUITES="$_ALL_SUITES test_require_interactive"
_ALL_SUITES="$_ALL_SUITES test_session_send_verify"
_ALL_SUITES="$_ALL_SUITES test_session_control"
_ALL_SUITES="$_ALL_SUITES test_screen_state test_screen_alerts test_approver_table test_approver_tick test_composer_menu test_prompt_keys"   # screen reader + approver; D21 menu-under-composer
_ALL_SUITES="$_ALL_SUITES test_codex_code_mode_host"
_ALL_SUITES="$_ALL_SUITES test_codex_windows_sandbox"
_ALL_SUITES="$_ALL_SUITES test_cloud_autoisolate"
_ALL_SUITES="$_ALL_SUITES test_blind_turn_guard"
_ALL_SUITES="$_ALL_SUITES test_card_who test_lane_cap_gemini"
_ALL_SUITES="$_ALL_SUITES test_redirect_order"
_ALL_SUITES="$_ALL_SUITES test_mc_stale_log"
_ALL_SUITES="$_ALL_SUITES test_sed_extract_targets"
_ALL_SUITES="$_ALL_SUITES test_quota"
_ALL_SUITES="$_ALL_SUITES test_model_denylist"
_ALL_SUITES="$_ALL_SUITES test_model_catalog test_codex_names"
_ALL_SUITES="$_ALL_SUITES test_utf8_guard"
_ALL_SUITES="$_ALL_SUITES test_supervise_pgroup_kill"
_ALL_SUITES="$_ALL_SUITES test_strays"
_ALL_SUITES="$_ALL_SUITES test_session_model_pin_guard"
_ALL_SUITES="$_ALL_SUITES test_session_exit_liveness test_session_start_identity"
_ALL_SUITES="$_ALL_SUITES test_wrapper_liveness"
_ALL_SUITES="$_ALL_SUITES test_stop_guard test_stop_guard_batch"
_ALL_SUITES="$_ALL_SUITES test_tmux_kill_safety"
_ALL_SUITES="$_ALL_SUITES test_pi_lane"
_ALL_SUITES="$_ALL_SUITES test_grokbot_lane"
_ALL_SUITES="$_ALL_SUITES test_lifecycle_fix"
_ALL_SUITES="$_ALL_SUITES test_state_lock_stale_breaker"
_ALL_SUITES="$_ALL_SUITES test_heartbeat_immortal_beacon"
_ALL_SUITES="$_ALL_SUITES test_gemini_effort_retry"
_ALL_SUITES="$_ALL_SUITES test_preflight_guard_exempt"
_ALL_SUITES="$_ALL_SUITES test_preflight_env_isolation"
_ALL_SUITES="$_ALL_SUITES test_heartbeat_arm_liveness test_heartbeat_autoarm test_heartbeat_stale_alarm test_heartbeat_rearm_command"
_ALL_SUITES="$_ALL_SUITES test_tier_churn"
_ALL_SUITES="$_ALL_SUITES test_sandbox_guard"
_ALL_SUITES="$_ALL_SUITES test_lane_down_marker test_lane_down_gate test_delegate_attribution"
_ALL_SUITES="$_ALL_SUITES test_devin_plan_quota test_devin_plan_tier test_devin_plan_fallback test_devin_refusal_overlap test_nowrite_watchdog test_advise_task_shape"
_ALL_SUITES="$_ALL_SUITES test_devin_nowrite_floor test_noinit_cap"
_ALL_SUITES="$_ALL_SUITES test_supervise_pid_baseline"
_ALL_SUITES="$_ALL_SUITES test_supervise_stop test_quiet_jobs"
_ALL_SUITES="$_ALL_SUITES test_supervise_events"
_ALL_SUITES="$_ALL_SUITES test_result_delivery"
_ALL_SUITES="$_ALL_SUITES test_plan_auto"   # a started plan advances by itself and reports what it cannot settle (lib/plan-auto.sh)
_ALL_SUITES="$_ALL_SUITES test_advise_rules"   # plan before cash, substitute index, per-use lanes (lib/advise-rules.sh)
_ALL_SUITES="$_ALL_SUITES test_token_cap"
_ALL_SUITES="$_ALL_SUITES test_cash_cap"   # per-job cash cap: warn, wrap-up note, park, resume (lib/cashcap.sh)
_ALL_SUITES="$_ALL_SUITES test_cash_cap_failclosed"   # cash cap refuses when it cannot read a live meter (H1-H3)
_ALL_SUITES="$_ALL_SUITES test_watch_lane"
_ALL_SUITES="$_ALL_SUITES test_parity_insource_refresh"
_ALL_SUITES="$_ALL_SUITES test_lib_symlink_loader"
_ALL_SUITES="$_ALL_SUITES test_bench_routing test_shared_findings"
_ALL_SUITES="$_ALL_SUITES test_devin_plan_quota_probe"
_ALL_SUITES="$_ALL_SUITES test_devin_free_ratelimit"
_ALL_SUITES="$_ALL_SUITES test_outcome_map"
_ALL_SUITES="$_ALL_SUITES test_model_proof"   # observed model kept apart from the requested one (lib/model-proof.sh)
_ALL_SUITES="$_ALL_SUITES test_verdict"   # a check result teaches advise, about the model that ran (lib/verdict.sh)
_ALL_SUITES="$_ALL_SUITES test_rules test_tool_boundaries test_decision_memory"
_ALL_SUITES="$_ALL_SUITES test_choices test_choice_history test_choice_inbox test_choice_sandbox test_choice_ticks test_choice_retries test_choice_watchdog"
_ALL_SUITES="$_ALL_SUITES test_state_map test_room_live test_acp_agent"   # state tables, encrypted local rooms, ACP stdio
_ALL_SUITES="$_ALL_SUITES test_admit"   # machine-wide heavy runs and background job pressure
_ALL_SUITES="$_ALL_SUITES test_load_plan"
_ALL_SUITES="$_ALL_SUITES test_machine"   # a job sent to another computer runs once or not at all (lib/machine.sh, machine-host.sh)
_ALL_SUITES="$_ALL_SUITES test_lane_plan_limit"
_ALL_SUITES="$_ALL_SUITES test_limit_park"   # a session at its plan limit parks its lane and moves the work (lib/limit-park.sh)
_ALL_SUITES="$_ALL_SUITES test_limit_hop_owner test_stopped_handoff"
_ALL_SUITES="$_ALL_SUITES test_stopped_disk"
_ALL_SUITES="$_ALL_SUITES test_failover_pick"
_ALL_SUITES="$_ALL_SUITES test_job_rc_guard_leak"
_ALL_SUITES="$_ALL_SUITES test_devin_edit_note"
_ALL_SUITES="$_ALL_SUITES test_conformance_suite_timeout test_bash_mode test_build_bash32"
_ALL_SUITES="$_ALL_SUITES test_timeout_capture"
_ALL_SUITES="$_ALL_SUITES test_session_probe_sigpipe"
_ALL_SUITES="$_ALL_SUITES test_exit_trap_chain"
_ALL_SUITES="$_ALL_SUITES test_factory_land"
_ALL_SUITES="$_ALL_SUITES test_declared_files test_declared_land"
_ALL_SUITES="$_ALL_SUITES test_factory_tasks test_handoff_names test_advice_history test_factory_dispatch test_review_revisions test_plan_records"
_ALL_SUITES="$_ALL_SUITES test_land_target test_plan_clashes"
_ALL_SUITES="$_ALL_SUITES test_lock_owner_probe"
_ALL_SUITES="$_ALL_SUITES test_factory_exclude"
_ALL_SUITES="$_ALL_SUITES test_crew"   # crew transaction: only finished, committed work is integrated; nothing unsaved is deleted or overwritten
_ALL_SUITES="$_ALL_SUITES test_factory_flow test_factory_flow_l5"   # the plan scheduler and flows; parallel plans, gate, review cap, plan start
_ALL_SUITES="$_ALL_SUITES test_windows_jq_lines test_cloud_claim"
_ALL_SUITES="$_ALL_SUITES test_jq_text"   # lib/jq-text.sh: same text as jq through tr, fewer processes; one jq per task list
_ALL_SUITES="$_ALL_SUITES test_fanout test_underused test_cc_plan_slow"   # wide by default: derived cap, EVENT underused, FAN OUT nudge; D14 slow plan read
_ALL_SUITES="$_ALL_SUITES test_factory_e2e"
_ALL_SUITES="$_ALL_SUITES test_factory_pstack"
_ALL_SUITES="$_ALL_SUITES test_job_meta_lane"
_ALL_SUITES="$_ALL_SUITES test_reconcile_launch_grace"
_ALL_SUITES="$_ALL_SUITES test_perm_profiles"
_ALL_SUITES="$_ALL_SUITES test_perm_ask_tokens test_perm_ask_hook"
_ALL_SUITES="$_ALL_SUITES test_session_relaunch_live"
_ALL_SUITES="$_ALL_SUITES test_handover"
_ALL_SUITES="$_ALL_SUITES test_done_contract test_guards test_honesty test_honesty_life test_honesty_wire test_honesty_hardening test_git_exclude"
_ALL_SUITES="$_ALL_SUITES test_session_effort_guard"
_ALL_SUITES="$_ALL_SUITES test_cloudrun test_cloudrun_winpty test_lane_status test_watcher_cwd"
_ALL_SUITES="$_ALL_SUITES test_heavy"
_ALL_SUITES="$_ALL_SUITES test_accounts test_budgets"
_ALL_SUITES="$_ALL_SUITES test_hub test_hub_truth test_hub_export_truth test_hub_attn test_hub_queue test_boost test_safe_claims test_hub_home test_hub_plan_refresh test_hub_project_state test_hub_mc2 test_hub_mc3 test_hub_mc4 test_hub_tanks test_hub_states test_hub_csp test_plan_probe test_limits_staleness test_cleanup_manifest test_limit_gate test_spend_consent test_lane_billing test_lanemsg test_portable_mtime test_disk_policy test_disk_monitor_proc test_disk_gate_failsafe test_disk_r2 test_disk_r3 test_disk_settings_lint test_disk_gate_env test_disk_stop_race test_hub_speed test_plan_meters"
_ALL_SUITES="$_ALL_SUITES test_no_pipe_grep_q test_no_pipe_grep_q_fixtures test_case_in_substitution test_tests_set_home test_no_real_browser test_no_gnu_timeout test_no_subst_ppid test_declare_f_roundtrip test_agy_headless test_agy_session_home"
_ALL_SUITES="$_ALL_SUITES test_attention"   # one attention state per lane (lib/attention.sh)
_ALL_SUITES="$_ALL_SUITES test_hub_pileup test_job_slots test_hub_slow"   # exports never pile up; one job cap per machine; a slow export is waited for
_ALL_SUITES="$_ALL_SUITES test_job_state"   # one meaning per job state, and the cancel transition (lib/job_state.sh)
_ALL_SUITES="$_ALL_SUITES test_keycards"
_ALL_SUITES="$_ALL_SUITES test_state_upkeep"   # files runs leave under OSRC_HOME, the event log rotation
_ALL_SUITES="$_ALL_SUITES test_no_dead_pid_scan"
_ALL_SUITES="$_ALL_SUITES test_python_utf8"
_ALL_SUITES="$_ALL_SUITES test_release_0175"
_ALL_SUITES="$_ALL_SUITES test_sigint_ignored_start"
_ALL_SUITES="$_ALL_SUITES test_lane_coord test_send_lock_wait test_rv_watch"   # file leases + inbox --wait; concurrent sends wait for the ledger lock
_ALL_SUITES="$_ALL_SUITES test_rv_disk"   # 0.18.0 release review: cleanup <id> content safety, disk pause records
_ALL_SUITES="$_ALL_SUITES test_rv_hub test_rv_factory"   # release review pass 2 (F32-F58): Mission Control truth, hub token, factory verdicts, landing, gates, plan start
_ALL_SUITES="$_ALL_SUITES test_notify test_notify_paths test_notify_switch"   # lane needs-you/done reaches the person: dedupe, cap, quiet hours, channels
_ALL_SUITES="$_ALL_SUITES test_plumbing_lanes_plans"   # ship-task Devin rung, --provider alias table, plan start reruns, current plan per owner
_ALL_SUITES="$_ALL_SUITES test_naming_aliases"   # friendly aliases (checkin, spend, advisors, connect, supervise --install, autopilot/ask-first) reach the same handler
_ALL_SUITES="$_ALL_SUITES test_first_run"   # install-cli launcher (resolution, never overwrite) + one-time first-run hello
_ALL_SUITES="$_ALL_SUITES test_retry_search"   # retries search, not repeat: Tried already + start from the best attempt
_ALL_SUITES="$_ALL_SUITES test_swarm test_difference_cards"   # independent peers, judges and finding coverage
_ALL_SUITES="$_ALL_SUITES test_hub_phone test_hub_phone_ack"   # Mission Control on the phone: hub link pin, EVENT mc-sync, payload caps; baseline moves only on hub link synced, owned lock (M9/M10)
_ALL_SUITES="$_ALL_SUITES test_conformance_zero_suites test_devin_probe_ratelimit"   # a filter selecting no suite fails; doctor + sibling probe know the free-model rate limit
_ALL_SUITES="$_ALL_SUITES test_preflight_gate test_conformance_shards test_step_helpers"   # the local gate and this list: silent crashes, missing files, even shards
_ALL_SUITES="$_ALL_SUITES test_devin_mcp_reap test_devin_harvest test_sendq_races"   # D8 + D21 sendq races (torture); D8: Devin jobs get a lean MCP home (only --with mcp= servers)
# test_devin_harvest (torture H12): overlay harvest keeps symlinks, never clobbers concurrent user edits, keeps Devin config.json writes
_PYTHON_SUITES="test_git_target test_patient_waits test_disk_safety test_approval_audit test_shim test_sealed_runner test_sealed_fixes test_review_packet test_supervise_signal test_lean_launch test_rotation_context test_supervise_auto test_agentic_local_cert test_review_lifecycle test_supervise_tick test_sandbox_final test_shell_scratch test_hub_post_body test_hub_life test_team_leads test_survival"
_ALL_SUITES="$_ALL_SUITES $_PYTHON_SUITES"
# Per-suite wall-clock bound. A suite that wedges must fail the gate loudly and quickly, not park
# it: without a bound a busy-spinning suite would hold the gate indefinitely. Default 600s,
# override with OSRC_SUITE_TIMEOUT (seconds; 0 disables the bound; a non-numeric value falls
# back to the default). The kill reuses outsourcerer.sh's _kill_tree technique (recursive ppid
# walk, TERM, grace, KILL; no setsid, no `kill -- -PGID`, no `timeout` binary), because killing
# only the direct child leaves a suite's forked racers and background jobs spinning. The engine
# is NOT sourced; the walk is mirrored here so the gate stays independent of the code it gates.
_SUITE_TIMEOUT_DEFAULT=600
_suite_descendants() {   # echo ALL descendant pids of $1 (recursive, parent-before-child order)
  local p
  if have pgrep; then
    for p in $(pgrep -P "$1" 2>/dev/null); do echo "$p"; _suite_descendants "$p"; done
  else
    # No pgrep (Git Bash / MSYS): derive children from `ps`. Column layout DIFFERS: System-V `ps -ef`
    # is "UID PID PPID ..." but MSYS `ps` is "PID PPID ...", so locate the PID/PPID columns from the
    # header instead of assuming positions.
    ps -ef 2>/dev/null | awk -v pp="$1" '
      NR==1 { for(i=1;i<=NF;i++){ u=toupper($i); if(u=="PID")pc=i; else if(u=="PPID")ppc=i } next }
      (pc && ppc && $ppc==pp) { print $pc }
    ' | while IFS= read -r p; do [ -n "$p" ] && { echo "$p"; _suite_descendants "$p"; }; done
  fi
}
_suite_kill_tree() {   # TERM the whole subtree deepest-first, then KILL survivors.
  local pid="$1" all rev p
  all="$pid $(_suite_descendants "$pid")"
  rev=""; for p in $all; do rev="$p $rev"; done          # reverse -> deepest child first, root last
  for p in $rev; do kill -TERM "$p" 2>/dev/null; done
  sleep 2
  all="$pid $(_suite_descendants "$pid")"; rev=""; for p in $all; do rev="$p $rev"; done
  for p in $rev; do kill -KILL "$p" 2>/dev/null; done
}
_suite_ppid_of() {   # echo the ppid of $1; empty when it cannot be determined (treated as "not ours")
  local out
  out="$(ps -o ppid= -p "$1" 2>/dev/null | tr -d '[:space:]')"
  if [ -n "$out" ]; then printf '%s' "$out"; return; fi
  # ps without -o/-p (some busybox/MSYS builds): locate the PID/PPID columns from the header,
  # same as the no-pgrep branch above.
  ps -ef 2>/dev/null | awk -v me="$1" '
    NR==1 { for(i=1;i<=NF;i++){ u=toupper($i); if(u=="PID")pc=i; else if(u=="PPID")ppc=i } next }
    (pc && ppc && $pc==me) { print $ppc }
  '
}
_run_unit_suite_bounded() {   # <suite.sh>; results in _suite_out, _suite_rc, _suite_timed_out, _suite_secs
  # Capture rather than discard: a failing suite whose output went to /dev/null makes a CI log say
  # "test_x FAILED" and nothing else, which is the difference between a fixable report and a mystery.
  # Output goes through a private file, not the command-substitution pipe: a missed grandchild
  # holding that pipe would keep the capture blocked long after the bound fired. Static suites must
  # not inherit a live status beacon; it can outlive a focused test and perturb unrelated
  # supervisor-label assertions. Fresh OSRC_HOME per suite: a shared home let one suite's
  # jobs/sessions/locks/registry state perturb a later tmux/session-heavy suite, so suites that
  # pass standalone failed only in the aggregate. Isolate the state (a suite that sets its own
  # OSRC_HOME still overrides this).
  local suite="$1" secs out_file pid_file expired _home root wd_pid _st pp0 _t0=$SECONDS
  export TMPDIR="${TMPDIR:-/tmp}"
  _suite_out=""; _suite_rc=0; _suite_timed_out=0; _suite_secs=""; _suite_took=0
  case "${OSRC_SUITE_TIMEOUT:-}" in
    0) secs=0 ;;                                   # 0 explicitly disables the bound
    ''|*[!0-9]*) secs="$_SUITE_TIMEOUT_DEFAULT" ;; # unset or non-numeric falls back to the default
    *) secs="$OSRC_SUITE_TIMEOUT" ;;
  esac
  _suite_secs="$secs"
  out_file="${_suite_out_at:-}"; [ -n "$out_file" ] || out_file="$(mktemp "${TMPDIR%/}/osrc-suite-out.XXXXXX")" || { _suite_rc=127; return 127; }
  pid_file="$out_file.pid"
  expired="$out_file.expired"
  # Never risk an empty OSRC_HOME: the suite would run against the user's real ~/.outsourcerer.
  _home="$(mktemp -d)" || { rm -f "$out_file" 2>/dev/null; _suite_rc=127; return 127; }
  mkdir -p "$_home/home" || { _suite_rc=127; return 127; }
  # The SUITE stays in the FOREGROUND. A background job starts with SIGINT/SIGQUIT ignored, and a
  # shell cannot trap or reset a signal that was ignored at entry, so every INT trap in a suite or
  # in the engine (_supervise, the obligation guard, the fifo streamer, the fallback runner) would
  # silently never install, and the suites would prove something different from before. Only the
  # WATCHDOG is backgrounded. The root pid reaches it through a file: bash -c writes its own pid
  # (exec keeps it, so it IS the suite root) plus the ppid it was launched with, and the watchdog
  # reads both after the bound expires. The ppid is recorded at launch instead of compared against
  # $$ later because $$ keeps the TOP-level shell's pid inside subshells (bash 3.2 has no
  # BASHPID), so any caller from a subshell would make a $$ comparison read the wrong parent.
  wd_pid=""
  if [ "$secs" -gt 0 ] 2>/dev/null; then
    # Pure-bash watchdog (works on macOS bash 3.2, Linux, Git Bash: no timeout/setsid/pgid kills).
    # When the suite finishes first, TERM makes this subshell kill its own sleep and exit, so no
    # stray sleep outlives the suite. When the timer wins, the suite is killed WITH its whole tree.
    (
      # jobs -p, not a captured $!: a TERM landing between `sleep &` and `_wd_sleep=$!` would see
      # the variable still empty and exit leaving the timer orphaned for the full bound. The jobs
      # table knows the child the moment it forks, so the trap reaps it in either order.
      trap 'kill $(jobs -p) 2>/dev/null; exit 0' TERM
      sleep "$secs" & _wd_sleep=$!
      wait "$_wd_sleep"
      # Tolerate a pidfile that does not exist yet, or a suite already gone.
      root=""; _pp0=""
      [ -f "$pid_file" ] && read -r root _pp0 < "$pid_file" 2>/dev/null
      case "$root" in ''|*[!0-9]*) exit 0 ;; esac
      case "${_pp0:-}" in ''|*[!0-9]*) exit 0 ;; esac
      # A zombie means the suite just exited on its own and is merely unreaped; its real exit
      # code must win over the bound.
      _st="$(ps -o state= -p "$root" 2>/dev/null | tr -d '[:space:]')"
      # ps without -o state= (busybox/Alpine) yields nothing even for a live PID; fall back to the
      # portable kill -0 liveness probe so the bound still fires.
      if [ -z "$_st" ] && kill -0 "$root" 2>/dev/null; then _st="R"; fi
      case "$_st" in Z*|"" ) exit 0 ;; esac
      # Never kill a recycled pid: act only while the root still has the ppid it was launched
      # with, which is the gate shell that ran it (the gate blocks on the foreground suite, so
      # the ppid cannot legitimately change while the suite is ours).
      [ "$(_suite_ppid_of "$root")" = "$_pp0" ] || exit 0
      : > "$expired" 2>/dev/null
      _suite_kill_tree "$root" 2>/dev/null
    ) &
    wd_pid=$!
  fi
  _suite_pid_file="$pid_file"
  # The caller's fd2 is scoped to /dev/null around the foreground run: when the watchdog kills
  # the suite, THIS shell would print a "Terminated: 15" diagnostic for its foreground child into
  # the gate log, which is exactly the noise the timeout report replaces. The suite's own stderr
  # is unaffected (its command redirect sends it to the capture file).
  { HOME="$_home/home" OSRC_HOME="$_home" OSRC_HEARTBEAT_DISABLED=1 "${_conf_bash:-bash}" -c 'echo "$$ $PPID" > "$1"; case "$2" in *.py) exec python3 "$2" ;; *) exec "$3" "$2" ;; esac' _ "$pid_file" "$suite" "${_conf_bash:-bash}" >"$out_file" 2>&1; _suite_rc=$?; } 2>/dev/null
  _suite_pid_file=""
  if [ -n "$wd_pid" ] && [ -f "$expired" ]; then
    # Timer won: let the watchdog finish its kill, then walk the tree once more so a descendant
    # that ignored TERM (the wedged-tool shape) is KILLed rather than left spinning. The pidfile
    # is read exactly the way the watchdog reads it: it holds TWO numbers ("PID PPID"), so a
    # read that fused them into one pid would aim the walk at an unrelated process. The same
    # launch-ppid guard applies, and a root that is already gone is left alone.
    wait "$wd_pid" 2>/dev/null
    root=""; pp0=""
    [ -f "$pid_file" ] && read -r root pp0 < "$pid_file" 2>/dev/null
    case "$root" in ''|*[!0-9]*) root="" ;; esac
    case "${pp0:-}" in ''|*[!0-9]*) root="" ;; esac
    if [ -n "$root" ] && [ "$(_suite_ppid_of "$root")" = "$pp0" ]; then
      _suite_kill_tree "$root" 2>/dev/null
    fi
    _suite_timed_out=1
    _suite_rc=124
  elif [ -n "$wd_pid" ]; then
    kill "$wd_pid" 2>/dev/null; wait "$wd_pid" 2>/dev/null
  fi
  _suite_took=$((SECONDS - _t0))
  _suite_out="$(cat "$out_file" 2>/dev/null)"
  rm -f "$out_file" "$pid_file" "$expired" 2>/dev/null
  rm -rf "$_home" 2>/dev/null
  return 0
}
_report_unit_suite_result() {   # <suite-name>; reads the _suite_* state _run_unit_suite_bounded set
  if [ "$_suite_timed_out" -eq 1 ]; then
    bad "unit suite $1 TIMED OUT after ${_suite_secs}s"
    printf '%s\n' "$_suite_out" | grep -E '^(FAIL|SKIP)' | sed 's/^/      /'
  elif [ "$_suite_rc" -eq 0 ] && grep -q '^FAIL' <<<"$_suite_out"; then
    # A suite that prints failures but exits 0 would otherwise read as green forever.
    bad "unit suite $1 printed FAIL lines but exited 0 (its last line must exit non-zero on failure)"
    printf '%s\n' "$_suite_out" | grep -E '^FAIL' | sed 's/^/      /'
  elif [ "$_suite_rc" -eq 0 ]; then ok "unit suite $1 green"
    # A check a suite skipped for a missing precondition counts as skipped, not passed.
    while IFS= read -r _skl; do [ -n "$_skl" ] && note "$1: ${_skl#SKIP: }"; done <<<"$(printf '%s\n' "$_suite_out" | grep -E '^SKIP: ')"
  else
    bad "unit suite $1 FAILED"
    printf '%s\n' "$_suite_out" | grep -E '^(FAIL|SKIP)' | sed 's/^/      /'
    # On CI there is no machine to rerun the suite on, so keep its last lines in the log.
    if [ -n "${GITHUB_ACTIONS:-}" ] || [ -n "${OSRC_CONFORMANCE_VERBOSE:-}" ]; then
      echo "      --- last 60 lines of $1 ---"
      printf '%s\n' "$_suite_out" | tail -n 60 | sed 's/^/      | /'
    fi
  fi
}
# Ctrl-C must still stop everything, including a suite that ignores INT: the terminal already
# signals the whole foreground group, this sweep also kills the current suite's tree, then the
# gate itself exits instead of rolling on to the next suite.
_gate_int_sweep() {
  [ -n "${_suite_pid_file:-}" ] && [ -f "$_suite_pid_file" ] || return 0
  local root pp0
  read -r root pp0 < "$_suite_pid_file" 2>/dev/null || return 0
  case "$root" in ''|*[!0-9]*) return 0 ;; esac
  case "${pp0:-}" in ''|*[!0-9]*) return 0 ;; esac
  # Same recycled-pid guard as the watchdog: only sweep a root that still has the ppid it was
  # launched with, i.e. a child of this gate.
  [ "$(_suite_ppid_of "$root")" = "$pp0" ] || return 0
  _suite_kill_tree "$root" 2>/dev/null
}
# Unit suites talk to a PRIVATE tmux server. The engine uses tmux's default socket, and a pane
# opened on the developer's own server inherits THAT server's environment (the real HOME and
# PATH), not the suite's sandbox: a suite whose run auto-detached into a session was scoping the
# developer's real Devin skills home and launching the real devin CLI. TMUX_TMPDIR moves the
# default socket, so every pane a suite opens lands on a throwaway server with the suite's env.
# OSRC_CONFORMANCE_SHARD=i/n runs one of n shards (i is 1-based), split by running time in
# lib_shards.sh, so CI can run the gate as parallel jobs. The static checks run in every shard.
case "${OSRC_CONFORMANCE_SHARD:-}" in
  '') ;;
  */*) _sh_i="${OSRC_CONFORMANCE_SHARD%/*}"; _sh_n="${OSRC_CONFORMANCE_SHARD#*/}"
       case "$_sh_i$_sh_n" in *[!0-9]*|'') echo "FAIL: OSRC_CONFORMANCE_SHARD must be i/n"; exit 1 ;; esac
       [ "$_sh_n" -ge 1 ] && [ "$_sh_i" -ge 1 ] && [ "$_sh_i" -le "$_sh_n" ] || { echo "FAIL: OSRC_CONFORMANCE_SHARD out of range"; exit 1; }
       _sh_list="$(_shard_suites "$_sh_i" "$_sh_n" $_ALL_SUITES)" || { echo "FAIL: could not split the suites into shards"; exit 1; }
       _RUN_SUITES="$_sh_list"; echo "shard $_sh_i/$_sh_n:$(echo $_sh_list | wc -w) suites" ;;
  *) echo "FAIL: OSRC_CONFORMANCE_SHARD must be i/n"; exit 1 ;;
esac
# SIGINT still ignored (no python3/perl to reset it, see lib_sigint.sh): these suites assert INT
# traps, which cannot install, so they SKIP with the reason instead of failing for it.
if [ "$_osrc_sigint_rc" -ne 0 ]; then
  _INT_SKIP="test_p56_r2 test_conformance_suite_timeout test_factory_flow"; _kept=""
  for t in ${_RUN_SUITES-$_ALL_SUITES}; do
    case " $_INT_SKIP " in
      *" $t "*) note "$t: SIGINT was ignored when the gate started (a background job of a script) and no python3 or perl could reset it, so its INT traps cannot install; run the gate from a foreground shell" ;;
      *) _kept="$_kept $t" ;;
    esac
  done
  _RUN_SUITES="$_kept"
fi
# OSRC_CONFORMANCE_SUITES="a b": run only these unit suites (names from the list above; an unknown
# name fails the gate; a shard or the INT skip above still filters). The static checks still run.
if [ -n "${OSRC_CONFORMANCE_SUITES:-}" ]; then
  _sel=""
  for t in $OSRC_CONFORMANCE_SUITES; do
    case " $_ALL_SUITES " in *" $t "*) ;; *) echo "FAIL: OSRC_CONFORMANCE_SUITES names an unknown suite: $t"; exit 1 ;; esac
    case " ${_RUN_SUITES-$_ALL_SUITES} " in *" $t "*) _sel="$_sel $t" ;; esac   # keeps shard / INT-skip filtering
  done
  _RUN_SUITES="$_sel"
fi
# A filter that leaves nothing to run (OSRC_CONFORMANCE_SUITES of only whitespace, every named suite
# outside the shard, a shard past the list) must not end green on the static checks alone.
if [ -n "${_RUN_SUITES+x}" ] && [ -z "$(echo $_RUN_SUITES)" ]; then
  echo "FAIL: zero unit suites selected (OSRC_CONFORMANCE_SUITES='${OSRC_CONFORMANCE_SUITES-}' OSRC_CONFORMANCE_SHARD='${OSRC_CONFORMANCE_SHARD-}')"; exit 1
fi
# OSRC_TEST_BASH=/path/to/bash: every suite runs under that interpreter. The gate launches each
# suite with it, and a `bash` shim at the front of PATH sends every nested `bash ...` call and every
# `#!/usr/bin/env bash` script to it too. Scripts that name /bin/bash directly are not switched.
# In this mode TMPDIR is a symlink to a real directory (macOS's /var -> /private/var shape), and
# OSRC_TEST_TMPDIR_LINK=1 tells lib_scratch.sh to keep the link instead of resolving it, so the
# product sees a symlinked scratch path. OSRC_TEST_TMPDIR_LINK=0 keeps the old resolved TMPDIR.
_conf_bash=bash; _conf_bash_dir=""; _conf_tmp_real=""
_conf_path_prev="$PATH"; _conf_tmpdir_had="${TMPDIR+1}"; _conf_tmpdir_prev="${TMPDIR-}"
if [ -n "${OSRC_TEST_BASH:-}" ]; then
  case "$OSRC_TEST_BASH" in /*) ;; *) echo "FAIL: OSRC_TEST_BASH must be an absolute path: $OSRC_TEST_BASH"; exit 1 ;; esac
  [ -f "$OSRC_TEST_BASH" ] && [ -x "$OSRC_TEST_BASH" ] || { echo "FAIL: OSRC_TEST_BASH is not an executable file: $OSRC_TEST_BASH"; exit 1; }
  _conf_bash_ver="$("$OSRC_TEST_BASH" -c 'printf %s "$BASH_VERSION"' 2>/dev/null)"
  [ -n "$_conf_bash_ver" ] || { echo "FAIL: OSRC_TEST_BASH did not report a BASH_VERSION: $OSRC_TEST_BASH"; exit 1; }
  _conf_bash_dir="$(mktemp -d "${TMPDIR%/}/osrc-conf-bash.XXXXXX")" || { echo "FAIL: mktemp for the bash shim"; exit 1; }
  printf '#!/bin/sh\nexec "%s" "$@"\n' "$OSRC_TEST_BASH" > "$_conf_bash_dir/bash"
  chmod +x "$_conf_bash_dir/bash"
  PATH="$_conf_bash_dir:$PATH"; export PATH OSRC_TEST_BASH
  _conf_bash="$OSRC_TEST_BASH"
  echo "test bash: $OSRC_TEST_BASH (BASH_VERSION $_conf_bash_ver)"
  if [ "${OSRC_TEST_TMPDIR_LINK:-1}" != 0 ]; then
    _conf_tmp_real="$(mktemp -d "${TMPDIR%/}/osrc-conf-tmp.XXXXXX")" || { echo "FAIL: mktemp for the linked TMPDIR"; exit 1; }
    ln -s "$_conf_tmp_real" "$_conf_tmp_real.link" || { echo "FAIL: cannot symlink TMPDIR"; exit 1; }
    TMPDIR="$_conf_tmp_real.link"; OSRC_TEST_TMPDIR_LINK=1; export TMPDIR OSRC_TEST_TMPDIR_LINK
    echo "test TMPDIR: $TMPDIR -> $_conf_tmp_real"
  fi
fi
# A PATH shim routes EVERY tmux call a suite makes — its own and the engine's — onto a private
# named socket inside that suite's TMUX_TMPDIR, so kill-server can never reach the developer's
# real server even if TMUX leaks into a suite. Suites that fake tmux still win: they prepend
# their own fake-bin to PATH inside the suite.
_conf_shim_dir="$(mktemp -d "${TMPDIR%/}/osrc-conf-shim.XXXXXX")" || { echo "FAIL: mktemp for the tmux shim"; exit 1; }
# Under /tmp on purpose: macOS refuses socket paths over 104 bytes and its TMPDIR takes 57 of them.
_conf_tmux_dir="$(mktemp -d /tmp/osrc-ct.XXXXXX)" || { rm -rf "$_conf_shim_dir"; echo "FAIL: mktemp for the tmux sandbox"; exit 1; }
[ -d "$_conf_tmux_dir" ] || { echo "FAIL: tmux sandbox missing"; exit 1; }
_conf_tmux_real="$(command -v tmux 2>/dev/null || true)"
if [ -n "$_conf_tmux_real" ]; then
  printf '#!/bin/sh\nexec "%s" -L osrc-test-%s "$@"\n' "$_conf_tmux_real" "$$" > "$_conf_shim_dir/tmux"
  chmod +x "$_conf_shim_dir/tmux"
  PATH="$_conf_shim_dir:$PATH"; export PATH
fi
_conf_tmux_end() {
  local d
  env -u TMUX -u TMUX_PANE tmux -L osrc-test-$$ kill-server >/dev/null 2>&1
  for d in "$_conf_tmux_dir"/*/; do [ -d "$d" ] && env -u TMUX -u TMUX_PANE TMUX_TMPDIR="${d%/}" tmux -L osrc-test-$$ kill-server >/dev/null 2>&1; done
  rm -rf "$_conf_tmux_dir" "$_conf_shim_dir"
  [ -n "$_conf_bash_dir" ] && rm -rf "$_conf_bash_dir"
  [ -n "$_conf_tmp_real" ] && rm -rf "$_conf_tmp_real.link" "$_conf_tmp_real"
  # The shims and the linked TMPDIR are gone: point PATH and TMPDIR back at what the caller had,
  # so nothing after the unit suites resolves a deleted directory.
  PATH="$_conf_path_prev"; export PATH
  if [ -n "$_conf_tmpdir_had" ]; then TMPDIR="$_conf_tmpdir_prev"; export TMPDIR; else unset TMPDIR; fi
  unset OSRC_TEST_TMPDIR_LINK
}
_conf_tmux_had="${TMUX_TMPDIR+1}"; _conf_tmux_prev="${TMUX_TMPDIR-}"
export TMUX_TMPDIR="$_conf_tmux_dir"; unset TMUX TMUX_PANE
# The gate itself loads the machine; the factory's load brake would then pause the very launches a
# suite is testing. Suites that test the brake set or unset it themselves.
export OSRC_FACTORY_LOAD_MAX="${OSRC_FACTORY_LOAD_MAX:-0}"
# Suites log lane events; none of them may pop a real desktop notification (test_notify uses a stub).
export OSRC_NOTIFY="${OSRC_NOTIFY:-0}"
# How many suites run at once. 1 is the original one-at-a-time gate. Suites share nothing but the
# machine: each already gets its own OSRC_HOME, and in parallel each also gets its own tmux server.
_conf_cpus="$(getconf _NPROCESSORS_ONLN 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 1)"
case "$_conf_cpus" in ''|*[!0-9]*) _conf_cpus=1 ;; esac
case "${OSRC_CONFORMANCE_JOBS:-}" in
  ''|auto) _JOBS=4; [ "$_conf_cpus" -lt 4 ] && _JOBS="$_conf_cpus" ;;
  *[!0-9]*|0) _JOBS=1 ;;
  *) _JOBS="$OSRC_CONFORMANCE_JOBS" ;;
esac
[ "$_JOBS" -ge 1 ] 2>/dev/null || _JOBS=1

if [ "$_JOBS" -le 1 ]; then
  trap '_gate_int_sweep; _conf_tmux_end; exit 130' INT
  for t in ${_RUN_SUITES-$_ALL_SUITES}; do
    _suite_path="$SCRIPT_DIR/$t.sh"; [ -f "$_suite_path" ] || _suite_path="$SCRIPT_DIR/$t.py"
    if [ -f "$_suite_path" ]; then
      _run_unit_suite_bounded "$_suite_path"
      _report_unit_suite_result "$t"; echo "TIME: $t ${_suite_took}s"
    else bad "unit suite $t is registered but its file is missing"; fi
  done
else
  # Parallel pool. Job control (set -m) is what keeps a suite's signal handling the same as in the
  # foreground: without it, bash starts background jobs with SIGINT ignored, and every INT trap in
  # a suite or the engine would silently never install. Each worker runs the usual bounded runner
  # and leaves its result in files; results are reported in registry order, as soon as the next
  # suite in order is done, so the log reads the same as a serial run.
  _par_dir="$(mktemp -d "${TMPDIR%/}/osrc-conf-par.XXXXXX")" || { echo "FAIL: mktemp for the parallel pool"; exit 1; }
  _par_order=(); for t in ${_RUN_SUITES-$_ALL_SUITES}; do _par_order+=("$t"); done
  _par_n=${#_par_order[@]}; _par_pid=(); _par_done=()
  _par_sweep() {
    local k
    for k in "${!_par_pid[@]}"; do
      [ -n "${_par_pid[$k]}" ] && [ -z "${_par_done[$k]:-}" ] && _suite_kill_tree "${_par_pid[$k]}" 2>/dev/null
    done
  }
  trap '_par_sweep; _conf_tmux_end; rm -rf "$_par_dir"; exit 130' INT
  set -m
  _i=0; _l=0; _active=0
  while [ "$_i" -lt "$_par_n" ]; do
    while [ "$_l" -lt "$_par_n" ] && [ "$_active" -lt "$_JOBS" ]; do
      t="${_par_order[$_l]}"
      _suite_path="$SCRIPT_DIR/$t.sh"; [ -f "$_suite_path" ] || _suite_path="$SCRIPT_DIR/$t.py"
      if [ -f "$_suite_path" ]; then
        mkdir -p "$_conf_tmux_dir/$_l"   # a number keeps the socket path short
        ( export TMUX_TMPDIR="$_conf_tmux_dir/$_l"
          _suite_out_at="$_par_dir/$t.live"   # a worker that dies leaves behind what its suite had printed
          _run_unit_suite_bounded "$_suite_path"
          printf '%s' "$_suite_out" > "$_par_dir/$t.out"
          printf '%s %s %s %s\n' "$_suite_rc" "$_suite_timed_out" "$_suite_secs" "$_suite_took" > "$_par_dir/$t.meta.tmp"
          mv -f "$_par_dir/$t.meta.tmp" "$_par_dir/$t.meta"
          env -u TMUX -u TMUX_PANE tmux -L osrc-test-$$ kill-server >/dev/null 2>&1 ) >/dev/null 2>&1 &
        _par_pid[$_l]=$!; _active=$((_active + 1))
      else
        echo absent > "$_par_dir/$t.meta"; _par_done[$_l]=1
      fi
      _l=$((_l + 1))
    done
    _moved=0
    for _k in $(seq 0 $((_l - 1))); do
      # A worker that died without a result (killed from outside) is a failure, never a hang. The
      # result file is checked again AFTER ps: bash reaps finished jobs on its own, so a worker can
      # write its result and vanish between the first check and ps. An empty ps answer alone is not
      # death (ps can fail on a loaded machine); the pid must be gone too.
      if [ -z "${_par_done[$_k]:-}" ] && [ ! -f "$_par_dir/${_par_order[$_k]}.meta" ] && [ "$_moved" = 0 ] \
         && case "$(ps -o state= -p "${_par_pid[$_k]}" 2>/dev/null | tr -d '[:space:]')" in Z*) true ;; '') ! kill -0 "${_par_pid[$_k]}" 2>/dev/null ;; *) false ;; esac \
         && [ ! -f "$_par_dir/${_par_order[$_k]}.meta" ]; then
        { cat "$_par_dir/${_par_order[$_k]}.live" 2>/dev/null
          echo "FAIL: the worker running ${_par_order[$_k]} exited without a result"; } > "$_par_dir/${_par_order[$_k]}.out"
        echo "1 0 0 0" > "$_par_dir/${_par_order[$_k]}.meta"
      fi
      if [ -z "${_par_done[$_k]:-}" ] && [ -f "$_par_dir/${_par_order[$_k]}.meta" ]; then
        wait "${_par_pid[$_k]}" 2>/dev/null; _par_done[$_k]=1; _active=$((_active - 1)); _moved=1
      fi
    done
    while [ "$_i" -lt "$_par_n" ] && [ -f "$_par_dir/${_par_order[$_i]}.meta" ]; do
      t="${_par_order[$_i]}"
      if [ "$(cat "$_par_dir/$t.meta")" = absent ]; then bad "unit suite $t is registered but its file is missing"
      else
        read -r _suite_rc _suite_timed_out _suite_secs _suite_took < "$_par_dir/$t.meta"
        _suite_out="$(cat "$_par_dir/$t.out" 2>/dev/null)"
        _report_unit_suite_result "$t"; echo "TIME: $t ${_suite_took}s"
      fi
      _i=$((_i + 1)); _moved=1
    done
    [ "$_moved" = 1 ] || sleep 0.2
  done
  set +m
  rm -rf "$_par_dir"
fi

# 2. Security choke points present in source (defense-in-depth cross-check).
grep -q '_cloud_disclose "$disp"'                 "$SRC" && ok "U1 cloud gate wired at route_delegate choke point" || bad "U1 gate missing"
grep -q 'protected path needs --allow-downgrade'  "$SRC" && ok "U2 no-silent-escalation default present"          || bad "U2 default missing"
grep -q 'SECURITY DOWNGRADE'                      "$SRC" && ok "U2 downgrade is labeled, not silent"               || bad "U2 label missing"
grep -q '_validate_model_token'                   "$SRC" && ok "U3 model-token injection guard present"            || bad "U3 guard missing"
grep -q '_is_transport_failure'                   "$SRC" && ok "U4 transport-vs-task classifier present"           || bad "U4 classifier missing"
grep -q '_devin_model_for'                        "$SRC" && ok "availability-aware routing present"             || bad "availability-aware routing missing"
grep -q 'Read Edit Write Bash Grep Glob'          "$SRC" && ok "U7 mutating coding toolset granted (no bash wedge)" || bad "U7 toolset missing"
grep -q '_autodetach_should'                       "$SRC" && ok "D3 auto-detach trigger present"                       || bad "D3 trigger missing"
grep -q '^_lane_trusted_for_pwd()'                  "$SCRIPT_DIR/../lib/cloudgate.sh" && ok "per-repo lane trust resolver present"                  || bad "trust resolver missing"
grep -qE 'export[[:space:]]+OSRC_TRUST_LANE_ONCE'  "$SRC" && bad "per-invocation trust grant is exported (child jobs would inherit it)" || ok "trust grant is never exported (no inheritance)"
grep -q '_autodetach_run.*_bg_launch\|_bg_launch'  "$SRC" && ok "D3 auto-detach reuses bg machinery"                    || bad "D3 reuse missing"
grep -q '_blind_turn_guard'                          "$SRC" && ok "blind-turn guard present (refuses to end blind on live work)" || bad "blind-turn guard missing"
grep -q 'OSRC_BLIND_TURN_GUARD'                      "$SRC" && ok "blind-turn guard has an escape hatch"                  || bad "blind-turn guard escape hatch missing"
grep -q '_blind_turn_guard' <<<"$(awk '/^main\(\)/,0' "$SRC")" && ok "blind-turn guard is wired at turn-end in main"        || bad "blind-turn guard not wired in main"

# 2a. TEST REGISTRATION: a suite that exists but is not in the list above never runs. Four suites sat
# unregistered in this directory for a full release cycle, green locally and never executed by the
# gate. An unrun test is indistinguishable from no test, except that it looks like coverage.
_unreg=""
for _f in "$SCRIPT_DIR"/test_*.sh; do
  _n="$(basename "$_f" .sh)"
  case " $_ALL_SUITES " in *" $_n "*) ;; *) _unreg="$_unreg $_n" ;; esac
done
[ -z "$_unreg" ] && ok "every test_*.sh in this directory is registered with the runner" \
  || bad "test suite(s) present but never run by the gate:$_unreg"
_unreg=""
for _f in "$SCRIPT_DIR"/test_*.py; do
  _n="$(basename "$_f" .py)"
  case " $_PYTHON_SUITES " in *" $_n "*) ;; *) _unreg="$_unreg $_n" ;; esac
done
[ -z "$_unreg" ] && ok "every test_*.py in this directory is registered with the runner" \
  || bad "Python suite(s) present but never run by the gate:$_unreg"

# The other direction: a listed suite whose file was renamed or deleted must fail in every shard, and a
# suite listed twice would run twice.
_gone=""; _twice=""; _seen=" "
for _n in $_ALL_SUITES; do
  [ -f "$SCRIPT_DIR/$_n.sh" ] || [ -f "$SCRIPT_DIR/$_n.py" ] || _gone="$_gone $_n"
  case "$_seen" in *" $_n "*) _twice="$_twice $_n" ;; *) _seen="$_seen$_n " ;; esac
done
[ -z "$_gone" ] && ok "every registered suite has a file" || bad "registered suite(s) with no file:$_gone"
[ -z "$_twice" ] && ok "no suite is registered twice" || bad "suite(s) registered more than once:$_twice"

# 2b. INSTALL DRIFT: a second installed copy running different code than this one is the failure that
# makes every other gate here meaningless — the suite passes against a tree the user never executes.
# It has bitten twice: a stale standalone copy running old code, and edits made in one copy silently
# overwritten by a sync from the other.
_alt="$HOME/.claude/skills/outsourcerer/scripts/outsourcerer.sh"
if [ -f "$_alt" ] && [ "$(cd "$(dirname "$_alt")" && pwd -P)" != "$(cd "$(dirname "$SRC")" && pwd -P)" ]; then
  if cmp -s "$SRC" "$_alt"; then ok "second installed copy is byte-identical to this one"
  else bad "INSTALL DRIFT: $_alt differs from the tree under test — one of them is running stale code"; fi
fi

# 3. bash -n on the script + all sibling shell scripts.
for f in "$SRC" "$SCRIPT_DIR"/../run-or-model.sh "$SCRIPT_DIR"/../run-or-codex.sh; do
  [ -f "$f" ] || continue
  if bash -n "$f" 2>/dev/null; then ok "bash -n clean: $(basename "$f")"; else bad "bash -n FAILED: $(basename "$f")"; fi
done

_conf_tmux_end
if [ -n "$_conf_tmux_had" ]; then export TMUX_TMPDIR="$_conf_tmux_prev"; else unset TMUX_TMPDIR; fi
# Only a removed directory that is still on PATH counts: an empty dir name would match "::".
_conf_stale=""
for _d in "$_conf_bash_dir" "$_conf_shim_dir"; do
  [ -n "$_d" ] && case ":$PATH:" in *":$_d:"*) _conf_stale=path ;; esac
done
[ -z "${TMPDIR:-}" ] || [ -d "$TMPDIR" ] || _conf_stale="$_conf_stale tmpdir"
echo "after teardown: bash=$(command -v bash) TMPDIR=${TMPDIR:-unset} stale=${_conf_stale:-none}"
[ -z "$_conf_stale" ] || bad "teardown left PATH or TMPDIR pointing at a removed directory:$_conf_stale"
trap '_gate_int_sweep; exit 130' INT

echo
echo "=== LIVE lane matrix (effort x tools x real-repo) ==="
if [ "${OSRC_CONFORMANCE_LIVE:-0}" != "1" ]; then
  note "live lane probes skipped (set OSRC_CONFORMANCE_LIVE=1 to run; uses quota/tokens)"
elif ! FIX="$(mktemp -d)" || [ ! -d "$FIX" ]; then
  bad "live lane probes not run: mktemp -d failed (TMPDIR=${TMPDIR:-unset})"
else
  # Build a tiny real-repo fixture with a nonce the lane must READ (proves a real tool call).
  [ -n "$_conf_bash_dir" ] && note "live lane probes run under the default bash, not OSRC_TEST_BASH"
  trap 'rm -rf "$FIX"' EXIT
  nonce="OSRC-$$-CONFORMANCE"
  printf '%s\n' "$nonce" > "$FIX/nonce.txt"
  probe_lane() { # <label> <args...>
    local label="$1"; shift
    local out rc
    # OSRC_NO_AUTODETACH=1: the probe captures stdout (non-TTY), which would trigger D3 auto-detach
    # on capable/frontier tiers and return a job-id receipt instead of the answer — a false FAIL.
    out="$( cd "$FIX"; OSRC_CLOUD_ACK=1 OSRC_NO_AUTODETACH=1 "$SRC" "$@" --effort high "Read ./nonce.txt and reply with ONLY its contents." 2>&1 )"; rc=$?
    if grep -q "$nonce" <<<"$out"; then ok "LIVE $label: read the fixture (real tool call), rc=$rc"
    elif [ "$rc" -ne 0 ]; then note "LIVE $label: lane unavailable/failed (rc=$rc) — $(printf '%s' "$out" | tail -1)"
    else bad "LIVE $label: ran but did NOT read the nonce (tool grant broken?)"; fi
  }
  # Devin GLM (availability-aware routing fix — this is the exact path that used to 403 on OpenRouter).
  if have devin && { _t3b_pipe="$(devin auth status 2>/dev/null)" && grep -qi "logged in" <<<"$_t3b_pipe"; }; then
    probe_lane "devin/glm" run -m glm
  else note "LIVE devin: not installed / not logged in"; fi
  # Native Claude (subscription) if present.
  if have claude; then probe_lane "claude-native" run -m haiku; else note "LIVE claude-native: claude CLI absent"; fi
  # OpenRouter cc lane only if a key is present AND not over quota (best-effort).
  if grep -qE '^[[:space:]]*(export[[:space:]]+)?OPENROUTER_API_KEY=' "$HOME/.env" 2>/dev/null; then
    probe_lane "cc/openrouter-glm" --provider cc run -m glm
  else note "LIVE cc/openrouter: no OPENROUTER_API_KEY"; fi
fi

echo
echo "RESULT: $pass passed, $fail failed, $skip skipped"
[ "$fail" -eq 0 ]
