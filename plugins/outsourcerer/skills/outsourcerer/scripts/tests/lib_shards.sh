#!/usr/bin/env bash
# lib_shards.sh: splits the suite list into shards of similar running time. Sourced by conformance.sh.
#
# _SUITE_SECONDS holds the suites that take 20 seconds or more, as name:seconds. The numbers are
# estimates from CI logs, the slower of macOS and Linux. conformance.sh prints a TIME line per suite,
# so a number here can be corrected from any run. A suite that is not listed counts as quick.
_SUITE_SECONDS="
test_factory_flow:436
test_plumbing_lanes_plans:553
test_disk_policy:465
test_remote_review:399
test_hub_mc2:379
test_devin_nowrite_floor:312
test_factory_tasks:309
test_hub_export_truth:278
test_job_slots:251
test_watchsvc:244
test_factory_land:240
test_spend_attack:223
test_grokbot_lane:184
test_hub_truth:176
test_cleanup_manifest:171
test_factory_flow_l5:163
test_proof:163
test_hub_slow:148
test_supervise:147
test_spend_r2:138
test_supervise_dedupe:133
test_session_send_verify:130
test_factory_exclude:128
test_release_0175:124
test_devin_liveness:123
test_cloudrun:122
test_opencode_lane:106
test_supervise_lifecycle:83
test_agy_headless:78
test_skill_bundle:68
test_cc_devin_selfheal:65
test_plan_auto:60
test_nowrite_watchdog:59
test_plan_meters:57
test_lane_liveness:54
test_devin_grant_lock_share:53
test_limit_park:51
test_interactive_default:49
test_p56_r2:47
test_stale_lock_races:45
test_watch_lane:44
test_stall:44
test_devin_probe_strict:35
test_job_lifecycle:29
test_supervise_stop:26
test_winpty_session:22
test_atomic_lock_paths:20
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
