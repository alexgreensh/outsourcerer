#!/usr/bin/env bash
# lib_shards.sh: splits the suite list into shards of similar running time. Sourced by conformance.sh.
#
# _SUITE_SECONDS holds the suites that take 20 seconds or more, as name:seconds. The numbers are
# estimates from CI logs, the slower of macOS and Linux. conformance.sh prints a TIME line per suite,
# so a number here can be corrected from any run. A suite that is not listed counts as quick.
_SUITE_SECONDS="
test_factory_flow:499
test_remote_review:473
test_disk_policy:468
test_plumbing_lanes_plans:438
test_factory_tasks:357
test_watchsvc:312
test_spend_attack:302
test_proof:294
test_factory_land:269
test_factory_exclude:252
test_devin_nowrite_floor:251
test_cleanup_manifest:244
test_stall:234
test_supervise_dedupe:221
test_job_slots:214
test_supervise:180
test_opencode_lane:160
test_factory_pstack:146
test_hub_mc2:145
test_hub:137
test_spend_r2:137
test_hub_pileup:134
test_disk_gate_failsafe:128
test_factory_flow_l5:128
test_devin_liveness:124
test_lane_billing:124
test_release_0175:123
test_hub_mc3:118
test_supervise_lifecycle:103
test_cloudrun:101
test_session_send_verify:99
test_machine:97
test_hub_truth:93
test_limit_gate:89
test_p56_r2:86
test_failover_pick:80
test_agy_headless:79
test_skill_bundle:76
test_guards:75
test_main_sessions:75
test_disk_gate_env:74
test_honesty:73
test_t3_lane:72
test_waitfor:71
test_nowrite_watchdog:68
test_fx_mc2:67
test_hub_export_truth:67
test_rv_watch:66
test_hub_home:64
test_room_live:64
test_rv_hub:63
test_limit_hop_owner:62
test_spend_consent:62
test_screen_state:61
test_noinit_cap:60
test_devin_grant_lock_share:59
test_plan_auto:58
test_accounts:57
test_hub_slow:57
test_lane_liveness:56
test_stale_lock_races:55
test_loop_orphans:54
test_rules:51
test_shared_findings:51
test_disk_stop_race:49
test_hub_speed:49
test_rv_disk:47
test_approver_table:46
test_factory_e2e:46
test_mc_alive:46
test_interactive_default:44
test_help_only:43
test_approver_tick:41
test_devin_probe_strict:41
test_disk_r2:41
test_lane_coord:41
test_limit_park:41
test_supervise_events:41
test_disk_sweep:40
test_notify_paths:40
test_watch_lane:40
test_proof_detect:39
test_repro:39
test_cc_devin_selfheal:38
test_heartbeat_arm_liveness:36
test_shim:36
test_winpty_session:36
test_devin_plan_fallback:35
test_job_lifecycle:35
test_pane_mark:35
test_session_registry_end:35
test_lane_status:34
test_step_helpers:34
test_codex_names:33
test_load_plan:33
test_admit:31
test_devin_mcp_reap:31
test_supervise_lock:31
test_loops:30
test_disk_claim_end:29
test_live_models:29
test_grokbot_lane:28
test_retry_search:28
test_drive:27
test_loop_resume:27
test_output_truncation:27
test_session_exit_liveness:27
test_job_state:26
test_loop_escalate:26
test_atomic_lock_paths:24
test_cash_cap:24
test_model_catalog:24
test_cc_plan_slow:23
test_devin_free_ratelimit:23
test_hub_answer_wake:23
test_quota:23
test_swarm:23
test_advise:22
test_crew:22
test_handover:22
test_honesty_hardening:22
test_hub_mc4:22
test_job_meta_lane:22
test_lane_recovery:22
test_session_start_identity:22
test_first_run:21
test_lifecycle_fix:21
test_no_phantom_jobs:21
test_proof_default:21
test_cloud_autoisolate:20
test_devin_launch_gate:20
test_devin_refusal_overlap:20
test_honesty_life:20
test_vocab_hygiene:20
"

# _shard_suites <i> <n> <suite...> -> the suites of shard i of n, on one line, slowest first.
# Slow suites go one by one, slowest first, to the shard with the least time so far (ties: the lowest
# shard). Quick suites are dealt out in list order. Every suite lands in exactly one shard.
_shard_suites() {
  local i="$1" n="$2"; shift 2
  printf '%s\n' "$@" | awk -v i="$i" -v n="$n" -v table="$(echo $_SUITE_SECONDS)" '
    BEGIN { m = split(table, row, " "); for (k = 1; k <= m; k++) if (split(row[k], p, ":") == 2) secs[p[1]] = p[2] + 0 }
    $0 == "" { next }
    ($0 in secs) { slow[++s] = $0; next }
    { quick[++q] = $0 }
    END {
      for (a = 2; a <= s; a++) {   # insertion sort, slowest first; equal times keep list order
        x = slow[a]
        for (b = a - 1; b >= 1 && secs[slow[b]] < secs[x]; b--) slow[b + 1] = slow[b]
        slow[b + 1] = x
      }
      for (a = 1; a <= s; a++) {
        best = 1
        for (c = 2; c <= n; c++) if (load[c] + 0 < load[best] + 0) best = c
        load[best] += secs[slow[a]]
        if (best == i) out = out " " slow[a]
      }
      for (a = 1; a <= q; a++) if ((a - 1) % n + 1 == i) out = out " " quick[a]
      print substr(out, 2)
    }'
}
