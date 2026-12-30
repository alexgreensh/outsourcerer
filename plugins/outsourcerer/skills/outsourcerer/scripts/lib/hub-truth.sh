#!/usr/bin/env bash
# lib/hub-truth.sh -- Mission Control cards that tell the truth for every orchestrator. Sourced by
# outsourcerer.sh (and by hub.sh for suites that source it alone); defines functions only.
# Bash 3.2 and Git Bash safe: no associative arrays, no mapfile, no GNU-only flags without a fallback.
#
#  1. Derived cards. Each export derives a card's status, percent, summary and next step from the
#     lanes themselves (states, READY markers, review verdicts, merges, last activity). An
#     orchestrator's `hub report` words ride along as .reported with their age; they win only while
#     they are newer than the newest live evidence.
#  2. Orchestrator liveness: working, idle N min or gone, from the Claude session registry, the
#     heartbeat and the transcript. Loud alerts for "lanes running, orchestrator idle" and "lane
#     finished, nobody picked it up".
#  3. One card per project: sessions on the same project (explicit key, or same repo + name) merge.
#  4. One registry pass per export (_osrc_hub_cc_rows) and a single-flight export (cmd_hub_export).
#  5. attention: one value per lane, in the order references/hub.md writes down.

# Large JSON (a board, a project list) goes to jq on stdin, never in its arguments: Linux caps one argument at
# 128 KB, and a jq that could not start printed an empty export with rc 0.
# _osrc_hub_jcat <json-array>... -> one array holding the items of all of them.
_osrc_hub_jcat() { printf '%s\n' "$@" | jq -cs 'add // []'; }

# ---- 1. derive ----------------------------------------------------------------------------------
# dcount: lanes -> counts and the lanes worth naming. A lane's category comes from its status
# (review verdicts and done contracts are already folded in) and its live state.
_OSRC_HUB_DERIVE_JQ='
# dword: the status word a board wrote, in any case, alone or before a comma, bracket or dash
# ("Merged, main green", "Done (PR 82)"), or "Merged to main".
# lib/hub-assets/hub-work.js stage() is the same rule on the page.
def dword: (.status // "" | tostring | ascii_downcase | gsub("^\\s+|\\s+$"; "") | gsub("\u2019"; "\u0027") | sub("^round [0-9]+ "; "")
  | [match("^((checked and merged|merged|done\\?|done|landed|shipped|released|live|finished|completed?|cancell?ed|closed|stopped|interrupted|aborted|skipped|failed|errored|error|timed out|timeout|wedged|crashed|killed|rejected|unverified|paused|can\u0027t check|in review|review|reviewed|approved|ready to merge|ready for review|ready|handed in|permission-blocked|blocked|idle|queued|planned|to ?do|waiting|parked|not started|on hold)(?=$|[,.;:!]| [(\u2013\u2014-])|(blocked|waiting|parked|paused|on hold)(?= (on|by|for|until) )|(checked and merged|merged|landed|shipped|released|done|finished|completed?|closed|failed|crashed)(?= (to|in) )|(checked and merged|merged|landed|shipped|released)(?= (#|v)[0-9])|failed(?= [0-9]))").string][0]) // "";
def dcat: dword as $w | if $w | IN("merged", "checked and merged", "landed", "shipped", "released", "live") then "merged"
  elif ($w | IN("failed", "errored", "error", "timed out", "timeout", "wedged", "crashed", "killed", "rejected")) or .state == "failed" then "failed"
  elif $w | IN("canceled", "cancelled", "closed", "stopped", "interrupted", "aborted", "skipped") then "canceled"
  elif $w | IN("paused", "can\u0027t check") then "blocked"
  elif $w | IN("unverified", "done?", "in review", "review", "reviewed", "approved", "ready", "ready to merge", "ready for review", "handed in") then "ready"
  elif ($w | IN("done", "finished", "complete", "completed")) or .state == "done" then "done"
  elif ($w | IN("blocked", "permission-blocked")) or ((.state // "") | IN("approval", "question", "limit")) then "blocked"
  elif $w == "idle" or .state == "idle" then "idle"
  elif $w | IN("queued", "planned", "todo", "to do", "waiting", "parked", "not started", "on hold") then "waiting"
  else "working" end;
# dwhy: why a blocked lane waits (a disk-paused or limit-parked lane is not an approval prompt).
def dwhy: if .state == "question" then "question"
  elif .status == "Paused" or ((.note // "") | startswith("Paused")) then "paused"
  elif .state == "limit" then "limit"
  elif .state == "approval" then "approval" else "blocked" end;
def dwhyt: {approval: "waiting for approval", question: "waiting for an answer", paused: "paused (low disk)",
  limit: "at a usage limit", blocked: "blocked"}[.];
def dcount: (. // []) | map(. + {_c: dcat}) as $l
  | reduce ("working","blocked","idle","waiting","ready","done","merged","failed","canceled") as $k
      ({n: ($l | length)}; .[$k] = ([$l[] | select(._c == $k)] | length))
  | . + {pick: (reduce ("blocked","ready","done","failed") as $k ({};
           .[$k] = ([$l[] | select(._c == $k) | (.short // .id)] | .[0:3]))),
         why: (reduce ($l[] | select(._c == "blocked") | dwhy) as $w ({}; .[$w] += 1)),
         finished: [$l[] | select((._c | IN("ready","done","failed")) and ((.ended // false) | not) and (.activeAt // 0) > 0)
                   | {id, short: (.short // .id), at: .activeAt, c: ._c}]};
# dnow: a session doing its job right now, the one meaning of "working" on every page. Held, paused, handed-in
# and finished-but-unchecked jobs are not; the ones that need a person are counted as stuck or as questions.
def dnow: dcat as $c | ((.ended // false) | not) and ((.state // "") | IN("idle", "done", "failed") | not) and $c == "working";
def dplural($n; $w): "\($n) \($w)\(if $n == 1 then "" else "s" end)";
def dnames($a; $n): ($a | join(", ")) + (if $n > ($a | length) then " and \($n - ($a | length)) more" else "" end);
def dtext: . as $c
  | ((.why // {}) | to_entries | map(select(.value > 0))) as $w
  | (if ($w | length) == 0 then [.blocked | tostring + " blocked"] else $w | map("\(.value) \(.key | dwhyt)") end) as $why
  | (if ($w | length) == 0 then ["blocked"] else $w | map(.key | dwhyt) end) as $whys
  | (if .n == 0 then null
     elif .working + .blocked > 0 then "building"
     elif .ready > 0 then "review"
     else "idle" end) as $st
  | (if .n == 0 then null else
      dplural(.n; "lane") + ": " + ([["working","working"],["blocked",""],["idle","idle"],["waiting","not started or parked"],
        ["ready","ready for review"],["done","done"],["merged","merged"],["failed","failed"],["canceled","canceled"]]
        | map(select($c[.[0]] > 0) | if .[0] == "blocked" then $why[] else "\($c[.[0]]) \(.[1])" end) | join(", ")) end) as $sum
  | (if .blocked > 0 then "Unblock " + dnames(.pick.blocked; .blocked) + ": " + ($whys | join(", "))
     elif .ready > 0 then "Review " + dnames(.pick.ready; .ready)
     elif (.unseen.done // []) != [] then "Pick up the result of " + dnames(.unseen.done[0:3]; .unseen.done | length)
     elif (.unseen.failed // []) != [] and .working == 0 then "Look at the failed " + dnames(.unseen.failed[0:3]; .unseen.failed | length)
     elif .working > 0 then "Wait for " + dplural(.working; "working lane")
     else null end) as $next
  | {status: $st, summary: $sum, next: $next};
def dmerge: reduce .[] as $c ({n:0,working:0,blocked:0,idle:0,waiting:0,ready:0,done:0,merged:0,failed:0,canceled:0,
    pick:{blocked:[],ready:[],done:[],failed:[]}, finished:[], evidenceAt:0};
  reduce ("n","working","blocked","idle","waiting","ready","done","merged","failed","canceled") as $k (.; .[$k] += ($c[$k] // 0))
  | reduce ("blocked","ready","done","failed") as $k (.; .pick[$k] = ((.pick[$k] + ($c.pick[$k] // []))[0:3]))
  | .why = reduce (($c.why // {}) | to_entries[]) as $e (.why // {}; .[$e.key] += $e.value)
  | .finished += ($c.finished // []) | .evidenceAt = ([.evidenceAt, ($c.evidenceAt // 0)] | max));
# attention: what a lane asks of you, most urgent first (references/hub.md, "Attention"). Stalled lanes
# are the ones whose nudge did not help (lib/mc_alive.sh needs-you alerts).
def lattn($stalled): if .state == "approval" then "approval" elif .state == "question" then "question"
  elif (.proof.stopped? // false) == true then "proof" elif .reviewNeedsYou != null then "review"
  elif ((.id // "") | IN($stalled[])) then "stalled" elif .state == "limit" then "limit"
  else (dcat | if . == "ready" then "ready" elif . == "failed" then "failed"
               elif IN("done","merged","canceled") then "finished"
               elif IN("blocked","idle","waiting") then "waiting" else "working" end) end;
def iso_ep: if type == "string" and length > 0 then (sub("\\.[0-9]+"; "") | fromdateiso8601? // null) else null end;'

# _osrc_hub_derive <lanes-json> <evidence-epoch> -> derived JSON {counts..., evidenceAt, status, summary, next}.
# No percent: finished lanes over lanes says nothing about a plan (2 of a 20-step plan's first 2 lanes
# done is not 100%), so a percent comes only from a board or the orchestrator's own report.
_osrc_hub_derive() {
  jq -c --argjson ev "${2:-0}" "$_OSRC_HUB_DERIVE_JQ"' dcount + {evidenceAt: $ev} | . + dtext' <<<"$1" 2>/dev/null
}

# ---- 2. one registry pass + orchestrator liveness -------------------------------------------------
# _osrc_hub_cc_rows -> one line per Claude Code session file:
#   sid|cwd|status|status-updated-ms|pid|job|waiting-for|alive(0/1)|transcript-mtime
# ONE jq over every file (per-file only if one is malformed), kill -0 per pid and one stat pass for
# the transcripts. The export computes it once (_OSRC_HUB_CC_ROWS) and every reader reuses it. The cache
# counts only once _OSRC_HUB_CC_ROWS_SET=1: bash 3.2's bare `local X` leaves X set and empty.
_osrc_hub_cc_rows() {
  if [ "${_OSRC_HUB_CC_ROWS_SET:-}" = 1 ]; then printf '%s' "${_OSRC_HUB_CC_ROWS:-}"; return 0; fi
  local d="${OSRC_CLAUDE_SESSIONS_DIR:-$HOME/.claude/sessions}" pd="${OSRC_CLAUDE_PROJECTS_DIR:-$HOME/.claude/projects}"
  local f raw flt sid cwd st su pid job wf alive tp
  [ -d "$d" ] && have jq || return 0
  local -a fs=() tps=()
  for f in "$d"/*.json; do [ -f "$f" ] && [ ! -L "$f" ] && fs+=("$f"); done
  [ "${#fs[@]}" -gt 0 ] || return 0
  flt='objects | [(.sessionId // ""), (.cwd // ""), (.status // ""), (.statusUpdatedAt // .updatedAt // 0), (.pid // ""), (.jobId // ""), (.waitingFor // "")]
       | map(tostring | gsub("[|\t\n\r]"; " ")) | join("|")'
  # A malformed file used to send every file through its own jq (150 sessions: 150 jq). Read line-wise
  # instead: a one-line file parses on its line; a file with a line that does not parse alone (pretty-
  # printed, or broken) is dropped from that pass and read whole on its own, where only a broken one
  # yields nothing. Lines carry their file name (\002) until then.
  # awk names the file on every line and ends a file's last line: Claude Code writes these files without a
  # newline, and jq -R alone joined them all into one line that did not parse.
  raw="$(awk '/[^[:space:]]/ { print FILENAME "\002" $0 }' "${fs[@]}" 2>/dev/null \
    | jq -rR "index(\"\\u0002\") as \$i | .[:\$i] as \$fn | .[\$i + 1:] | (try (fromjson | $flt | \$fn + \"\\u0002\" + .) catch (\"\\u0001\" + \$fn))" 2>/dev/null)"
  case "$raw" in *$'\001'*)
    local bad
    bad="$(printf '%s\n' "$raw" | grep $'^\001' | cut -c2- | sort -u)"
    raw="$(printf '%s\n' "$raw" | awk -F'\002' 'NR == FNR { b[$0] = 1; next } index($0, "\001") != 1 && !($1 in b)' <(printf '%s\n' "$bad") -)"
    while IFS= read -r f; do [ -n "$f" ] && raw="$raw
$(jq -r "$flt" "$f" 2>/dev/null)"; done <<EOF2
$bad
EOF2
    ;; esac
  raw="$(printf '%s\n' "$raw" | sed $'s/^[^\002]*\002//')"
  local rows=""
  while IFS='|' read -r sid cwd st su pid job wf; do
    case "$sid" in ''|.*|*[!A-Za-z0-9._-]*) continue ;; esac
    case "$pid" in ''|*[!0-9]*) continue ;; esac
    case "$su" in ''|*[!0-9]*) su=0 ;; esac
    alive=0; kill -0 "$pid" 2>/dev/null && alive=1
    tp="$pd/${cwd//[!A-Za-z0-9]/-}/$sid.jsonl"
    [ -f "$tp" ] && tps+=("$tp")
    rows="$rows$sid|$cwd|$st|$su|$pid|$job|$wf|$alive|$tp
"
  done <<EOF
$raw
EOF
  # One stat for every transcript (GNU first: GNU `stat -f` is filesystem status), joined by path.
  local mt=""
  if [ "${#tps[@]}" -gt 0 ]; then
    if stat -c %Y / >/dev/null 2>&1; then mt="$(stat -c '%Y|%n' "${tps[@]}" 2>/dev/null)"; else mt="$(stat -f '%m|%N' "${tps[@]}" 2>/dev/null)"; fi
  fi
  # The mtimes go in on stdin ahead of the rows: macOS awk rejects a multi-line -v ("newline in string").
  { [ -z "$mt" ] || printf '%s\n' "$mt"; printf '@rows\n%s' "$rows"; } | awk -F'|' -v OFS='|' '
    !r { if ($0 == "@rows") r = 1; else { p = index($0, "|"); if (p) t[substr($0, p + 1)] = substr($0, 1, p - 1) }; next }
    NF >= 9 { tp = $9; $9 = (tp in t) ? t[tp] : 0; print }'
}

# _osrc_hub_orch_state <sid> <now> -> {id, state: working|idle|gone, idleMin, lastAt}.
# Evidence: the session registry (process alive, busy/idle), the heartbeat (lib/hub-report.sh: the
# session's own commands and stop guard; a supervisor's tick never beats) and the transcript. A live process that is not busy is idle since its last sign of life;
# no live process and no sign of life for OSRC_MC_ORCH_GONE_MIN (240) min is gone.
_osrc_hub_orch_state() {
  local sid="$1" now="$2" last row st su alive tm gone="${OSRC_MC_ORCH_GONE_MIN:-240}" state idle
  case "$gone" in ''|*[!0-9]*) gone=240 ;; esac
  last="$(_osrc_hub_mt "$OSRC_HOME/hub/seen/$sid/.beat" \
    "${OSRC_CLAUDE_PROJECTS_DIR:-$HOME/.claude/projects}"/*/"$sid".jsonl)"
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  # A resumed session can leave an older file behind: the live row wins.
  row="$(_osrc_hub_cc_rows | awk -F'|' -v s="$sid" '$1 == s { if ($8 == 1) { print; f = 1; exit } if (r == "") r = $0 } END { if (!f && r != "") print r }')"
  if [ -n "$row" ]; then
    IFS='|' read -r _ _ st su _ _ _ alive tm <<EOF
$row
EOF
    case "$tm" in ''|*[!0-9]*) tm=0 ;; esac; [ "$tm" -gt "$last" ] && last="$tm"
    su=$(( ${su:-0} / 1000 )); [ "$su" -gt "$last" ] && [ "$su" -le "$now" ] && last="$su"
    if [ "$alive" != 1 ]; then state=gone
    else case "$st" in working|busy|running) state=working ;; *) state=idle ;; esac; fi
  elif [ "$last" -gt 0 ] && [ $(( now - last )) -lt 120 ]; then state=working
  elif [ "$last" -eq 0 ] || [ $(( now - last )) -ge $(( gone * 60 )) ]; then state=gone
  else state=idle; fi
  idle=0; [ "$last" -gt 0 ] && [ "$now" -gt "$last" ] && idle=$(( (now - last) / 60 ))
  jq -cn --arg id "$sid" --arg s "$state" --argjson i "$idle" --argjson l "$last" \
    '{id:$id, state:$s, lastAt:$l} + (if $s == "working" then {} else {idleMin:$i} end)'
}

# ---- 3. truth: live evidence vs the orchestrator's words, plus the loud alerts -------------------
# _osrc_hub_truth <project-json> <now>: the doc carries .derived (lib/hub.sh build) and .orchestrators.
# Running lanes and evidence newer than the report win; a report newer than every settled lane stays, with its
# age. A user's Mark done and a reported "shipped" with nothing running are never overridden.
_osrc_hub_truth() {
  local im="${OSRC_MC_ORCH_IDLE_MIN:-15}" pm="${OSRC_MC_PICKUP_MIN:-10}"
  case "$im" in ''|*[!0-9]*) im=15 ;; esac; case "$pm" in ''|*[!0-9]*) pm=10 ;; esac
  jq -c --argjson now "$2" --argjson im "$im" --argjson pm "$pm" "$_OSRC_HUB_DERIVE_JQ${_OSRC_ATTN_JQ:-}"'
    def mins($t): (($now - $t) / 60 | floor);
    # A result is unseen until its session shows life after it ended: the one rule for "Next" and for the alert.
    (.orchestrators // []) as $os | .id as $pid
    | def unseen: . as $f | ($os | map(select(.id == ($f.orch // $pid))) | .[0].lastAt // 0) < $f.at;
    (.derived // null) as $d
    | (if $d == null then null else ($d + {unseen: ([$d.finished[]? | select(unseen)]
        | {done: map(select(.c == "done") | .short), failed: map(select(.c == "failed") | .short)})}) | . + dtext end) as $d
    | (.reportedAt | iso_ep) as $rep
    | (if (.liveLanes // 0) > 0 then $now else ($d.evidenceAt // 0) end) as $ev
    | (if .reported then .reported + {ageMin: (if $rep then mins($rep) else null end)} else null end) as $r
    | ($d != null and $d.n > 0 and ($rep == null or $ev > $rep or (.liveLanes // 0) > 0)
       and (.shippedBy // "") != "user" and ((.status == "shipped" and (.liveLanes // 0) == 0) | not)) as $live
    | (if $r then .reported = $r else del(.reported) end)
    | if $live then
        . + {source:"live", status:$d.status, summary:$d.summary, summaryAt:($now | todate), cardStale:false}
        | del(.cardAgeMin)
        # Words stay while the report is younger than the card-stale window. Percent: the board one, else the
        # report percent while fresh; never one made from lane counts.
        | ($rep != null and ($now - $rep) < ((.cardStaleMin // 30) * 60)) as $fresh
        | (if ((.boardTracks // 0) > 0 and .pctSource != "report") or $fresh then . else del(.pct) end)
        | (if $fresh and ($r.next // "") != "" then .next = $r.next elif $d.next == null then del(.next) else .next = $d.next end)
        | (if ($fresh | not) and $r and $r.eta == .eta then del(.eta, .etaNote) else . end)
      else
        . + {source:(if $r then "report" else "live" end)}
        | (if $d == null then . else
            (if (.status // "") == "" and $d.status then .status = $d.status else . end)
            | (if ((.summary // "") == "" or ($r != null and ($r.summary // null) == null)) and $d.summary then
                 .summary = $d.summary | .summaryAt = ($now | todate) else . end)
            | (if (.next // "") == "" and (.cardStale // false | not) and $d.next then .next = $d.next else . end)
          end)
        | (if (.status // "") == "" then .status = "idle" else . end)
      end
    | (.orchestrators // []) as $o
    | ([$o[] | select((.running // 0) > 0 and .state != "working" and (.state == "gone" or (.idleMin // 0) >= $im))
        | {kind:"orch-idle", orch:.id, since:(if (.lastAt // 0) > 0 then .lastAt else null end),
           text:("lanes running, orchestrator " + (if .state == "gone" then "gone" else "idle \(.idleMin) min" end))}]
       + [($d.finished // [])[] | . as $f | select(.c != "failed" and mins(.at) >= $pm and unseen)
          | {kind:"unpicked", lane:$f.id, since:$f.at, text:("lane \($f.short) finished \(mins($f.at)) min ago, nobody picked it up")}]) as $al
    | (if ($al | length) > 0 then .alerts = ((.alerts // []) + $al) else . end)
    # One attention per lane.
    | ([.alerts[]? | select(.lane != null and ((.kind // "") | IN("unreviewed", "unpicked") | not)) | .lane]) as $st
    | (if has("lanes") then .lanes |= map(. + {attention: lattn($st)} | . + {attentionState: attn_hub, ask: attn_ask}) else . end)
    # A board lists tracks, not jobs. A job under it that waits on a person marks the track that names it (its
    # lane or id), else it is listed in jobsWaiting, so a held approval never hides behind a board.
    | def over: dcat | IN("done", "merged", "canceled");
      def names($j): (.lane == $j.id or .id == $j.id) and .orch == $j.orch and (over | not);
      [._jobs[]? | . + {attention: lattn($st)} | select(.attention | IN("approval", "question", "proof", "review", "stalled", "limit")) | . + {attentionState: attn_hub, ask: attn_ask}] as $jw
    | if ._jobs then .sessionsNow = ([._jobs[] | select(dnow and lattn($st) == "working")] | length)
        + ([.lanes[]? | select(.state == "working" and .attention == "working" and .ended != true)] | length) else . end
    | del(._jobs, .derived)
    | if ($jw | length) == 0 then . else
        (.lanes // []) as $ls
        | .lanes = [$ls[] | . as $t | ([$jw[] | . as $j | select($t | names($j))] | first) as $j
            | if $j == null then . else . + ($j | {attention, attentionState, ask, session, activeAt, note, prompt, action}
              | with_entries(select(.value != null))) end]
        | [$jw[] | . as $j | select(any($ls[]; names($j)) | not)] as $rest
        | if ($rest | length) > 0 then .jobsWaiting = $rest else . end end
  ' <<<"$1" 2>/dev/null || printf '%s' "$1"
}

# _osrc_hub_with_orch <project-json> <slug> <now> -> doc with .orchestrators [{...liveness, running}]
# and its finished lanes tagged with that orchestrator, ready for grouping and _osrc_hub_truth.
_osrc_hub_with_orch() {
  local o; o="$(_osrc_hub_orch_state "$2" "$3")" || o=""
  [ -n "$o" ] || { printf '%s' "$1"; return 0; }
  jq -c --argjson o "$o" '(.derived // {}) as $d
    | .orchestrators = [$o + {running: (($d.working // 0) + ($d.blocked // 0)), lanes: ($d.n // 0)}]
    | (if .derived then .derived.finished = [(.derived.finished // [])[] | . + {orch: $o.id}] else . end)' <<<"$1" 2>/dev/null || printf '%s' "$1"
}

# ---- 4. one card per project ----------------------------------------------------------------------
# _osrc_hub_group <projects-json-array> -> the array with sessions of one project merged into one card.
# Key: an explicit `hub report --project KEY`; else the repo/folder plus the reported name. A session
# that never named the project joins the one name reported in its folder; with none reported, its
# derived name and title ("Demo · ship 0.16.1") key it, so unrelated work in one repo stays apart. The card keeps the id of
# its primary session (one with a Mark done record, else a reported name, else the most recently
# active), lists every orchestrator, tags each lane and decision with its session (decisions keep
# their owner so answers reach the right session), and takes the newest report among them.
_osrc_hub_group() {
  jq -c "$_OSRC_HUB_DERIVE_JQ"'
    def loc: ((.repo // .folder // "") | ascii_downcase);
    def rname: (if has("_base") then "" else (.name // "") | ascii_downcase end);
    (map(select(.projectKey == null and loc != "" and rname != "")) | group_by(loc)
      | map({key: (.[0] | loc), value: (map(rname) | unique)}) | from_entries) as $names
    | map(. + {_gk: (if (.projectKey // "") != "" then "k:" + .projectKey
                     elif loc == "" then "id:" + .id
                     else (rname as $n | ($names[loc] // []) as $ns
                       | "f:" + loc + "|" + (if $n != "" then $n elif ($ns | length) == 1 then $ns[0]
                                            else "~" + ((._base // "") + " · " + (._detail // "") | ascii_downcase) end)) end)})
    | group_by(._gk)
    | map(if length == 1 then .[0] else
        (sort_by([(if (.shippedBy // "") == "user" or (._hasStatus // false) then 0 else 1 end),
                  (if has("_base") then 1 else 0 end), -([.orchestrators[]?.lastAt] | max // 0)]) ) as $m
        | ($m | max_by(.reportedAt // "")) as $rep
        | ($m[0].shippedBy // "") as $user
        | ($m[0] | del(.reported, .reportedAt, .pct, .eta, .etaNote, .next, .summary, .summaryAt, .cardStale, .cardAgeMin)
                 | if $user == "user" then . else del(.status) end)
        + ($rep | {reported, reportedAt, pct, eta, etaNote, next, summary, summaryAt, cardStale, cardAgeMin}
                + (if $user == "user" then {} else {status, shippedAt} end) | with_entries(select(.value != null)))
        # The board comes from the newest session that has one, also when another session leads the card.
        + ([$m[] | select((.boardTracks // 0) > 0)] | if length == 0 then {} else max_by(.boardUpdated // "")
            | {boardTracks, flow, themes, freeze, boardUpdated, pctSource} + (if .pctSource == "board" then {pct} else {} end)
            | with_entries(select(.value != null)) end)
        + ([$m[] | .repo // .history.repo // empty] | unique | if length == 1 then {repo:.[0]} else {} end)
        + {members: [$m[].id],
           lanes: [$m[] | .id as $o | .lanes[]? | . + {orch: $o}],
           decisions: [$m[] | .id as $o | .decisions[]? | . + {owner: $o}],
           alerts: [$m[].alerts[]?],
           _jobs: [$m[] | .id as $o | ._jobs[]? | . + {orch: $o}],
           proofStops: (if any($m[]; has("proofStops")) then [$m[] | .id as $o
             | (if has("proofStops") then .proofStops[]? else .lanes[]? | select((.proof.stopped? // false) == true or .reviewNeedsYou != null) end) | . + {orch: $o}] else null end),
           exportError: ([$m[].exportError // empty] | first),
           orchestrators: [$m[].orchestrators[]?],
           liveLanes: ([$m[].liveLanes // 0] | max),
           sessionsNow: ([$m[].sessionsNow // 0] | add), sessionsRun: ([$m[].sessionsRun // 0] | add),
           sessionsTotal: ([$m[].sessionsTotal // 0] | add),
           updatedAt: ([$m[].updatedAt // empty] | max), quiet: all($m[]; .quiet // false),
           derived: ([$m[].derived // empty] | if length == 0 then null else dmerge end)}
        | with_entries(select(.value != null))
      end)
    | map(del(._gk, ._hasStatus))' <<<"$1" 2>/dev/null || printf '%s' "$1"
}

# ---- 5. single-flight export ----------------------------------------------------------------------
# cmd_hub_export [--project <slug>] -> SCHEMA docs JSON on stdout (_osrc_hub_export_run, lib/hub.sh).
# One export at a time per argument set: a second caller reuses the one already running.
cmd_hub_export() {
  local k="all" a
  for a in "$@"; do _osrc_hub_slug_ok "$a" && k="p-$a"; done
  # "Check plans" asks the plans themselves, so it never settles for an export that does not.
  _osrc_hub_single_flight "$k.f${OSRC_HUB_FAST:-0}${OSRC_HUB_REFRESH:-0}${OSRC_HUB_CHECK_PLANS:+p}" _osrc_hub_export_run "$@"
}

# _osrc_hub_flight_dir -> this copy's own lock folder. Two installed versions share one state home; with
# one shared folder a new version waiting on an old one's export printed the OLD version's numbers.
_osrc_hub_flight_dir() {
  [ -n "${_OSRC_HUB_FLIGHT_ID:-}" ] || _OSRC_HUB_FLIGHT_ID="$(printf '%s %s' "${OSRC_VERSION:-0}" "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" | cksum | tr -dc '0-9')"
  printf '%s/hub/flight/v%s' "$OSRC_HOME" "$_OSRC_HUB_FLIGHT_ID"
}
# _osrc_hub_single_flight <key> <cmd...>: one export per key at a time. A caller that finds one in
# flight waits for it and prints its result (written after the caller arrived) instead of starting
# a second one. The leader refreshes the lock's mtime while it runs, so a slow export keeps it. A lock
# whose leader died, or one not refreshed for OSRC_HUB_EXPORT_STALE (60) s whatever pid it records (a
# SIGKILLed leader's pid can be reused), is taken over along with the leader's temp file;
# after OSRC_HUB_EXPORT_WAIT (180) s behind a live leader the caller gives up with rc 75. It never starts a
# second export: on a loaded machine every waiter did that at the same moment, which made each export
# slower still (35 at once, load 400). The leader's work runs in its own process with a guard beside it
# (_osrc_hub_guard), so it ends after OSRC_HUB_EXPORT_MAX (600) s, and within seconds of its caller's death.
# OSRC_HUB_EXPORT_REUSE=<s>: a finished result no older than that will do (the supervise tick).
_osrc_hub_born() { LC_ALL=C ps -o pid=,lstart= -p "$(printf '%s,' "$@" | sed 's/,$//')" 2>/dev/null | awk '{ $1 = $1; print }'; }   # "<pid> <start time>" each
_osrc_hub_end_tree() { # <pid> <its start time>: end its tree and its process group
  local n=0 walk now
  kill -0 -- "-$1" 2>/dev/null || { _osrc_hub_end_walk "$1"; return; }
  # The walk also finds children in a group of their own, but it lists all processes, and on an overloaded
  # machine that can stall for minutes. So it gets 5 s; ending the group needs no list.
  _osrc_hub_end_walk "$1" & walk=$!
  while kill -0 "$walk" 2>/dev/null && [ "$n" -lt 5 ]; do sleep 1; n=$((n + 1)); done
  kill -KILL "$walk" 2>/dev/null; wait "$walk" 2>/dev/null
  now="$(LC_ALL=C ps -o lstart= -p "$1" 2>/dev/null)"
  [ -z "$now" ] || [ -z "${2:-}" ] || [ "$now" = "$2" ] || return 0   # the pid belongs to another program now
  kill -TERM -- "-$1" 2>/dev/null || return 0
  sleep 2; kill -KILL -- "-$1" 2>/dev/null
}
_osrc_hub_end_walk() { # <pid>: TERM the tree, then KILL what is left, also a child whose parent went first
  local all p rev="" was now; all="$1 $(_descendants "$1")"
  for p in $all; do rev="$p $rev"; done
  was="$(_osrc_hub_born $all)"
  for p in $rev; do kill -TERM "$p" 2>/dev/null; done
  sleep 2
  # Not a pid that ended and now belongs to another program. No answer from ps proves nothing: then all of them.
  now="$(_osrc_hub_born $all)"
  for p in $all; do
    if [ -n "$was" ] && [ -n "$now" ]; then
      grep -qxF -- "$(grep "^$p " <<<"$was")" <<<"$(grep "^$p " <<<"$now")" || continue
    fi
    kill -KILL $(_descendants "$p") "$p" 2>/dev/null
  done
}
# _osrc_hub_guard <worker-pid> <caller-pid> <max-secs> [lock-dir]: end the worker's whole tree when it is time:
# over its limit, or its caller is gone. OSRC_HUB_CALLER_PID is the program behind that caller (the page's
# server): its death ends the export too. A pid not alive at the start is not one this shell can judge.
_osrc_hub_guard() {
  local w="$1" me="$2" end=$(( $(date +%s) + $3 )) lk="${4:-}" p="" ws now top="${OSRC_HUB_CALLER_PID:-}"; ws="$(LC_ALL=C ps -o lstart= -p "$1" 2>/dev/null)"
  case "$top" in ''|*[!0-9]*) top="$me" ;; esac; kill -0 "$top" 2>/dev/null || top="$me"
  while kill -0 "$w" 2>/dev/null; do
    if ! kill -0 "$me" 2>/dev/null || ! kill -0 "$top" 2>/dev/null || [ "$(date +%s)" -ge "$end" ]; then
      # Not a reused pid. By start time: an orphan's new parent is not always 1 (systemd --user, containers).
      # No answer from ps (a full process table, Git Bash) is no proof of reuse: the worker is still ended.
      now="$(LC_ALL=C ps -o lstart= -p "$w" 2>/dev/null)"
      if [ -z "$ws" ] || [ -z "$now" ] || [ "$now" = "$ws" ]; then _osrc_hub_end_tree "$w" "$ws"; fi
      return 0
    fi
    if [ -n "$lk" ]; then { IFS= read -r p < "$lk/pid"; } 2>/dev/null; [ "$p" != "$me" ] || touch "$lk" 2>/dev/null; fi
    sleep 2
  done
}
_osrc_hub_flight_sweep() { # <dir>: old temp files and results, and the folders of versions no longer in use
  find "$1" -maxdepth 1 -type f -name '*.json.*' -mmin +60 -exec rm -f {} + 2>/dev/null
  find "$1" -maxdepth 1 -type f -name '*.json' -mtime +1 -exec rm -f {} + 2>/dev/null
  # Each export renames into its own folder, so one in use stays fresh.
  find "${1%/*}" -mindepth 1 -maxdepth 1 -type d -name 'v[0-9]*' -mtime +7 -exec rm -rf {} + 2>/dev/null
  # Versions before 0.19 kept their results beside those folders.
  find "${1%/*}" -mindepth 1 -maxdepth 1 -type f -name '*.json*' -mtime +7 -exec rm -f {} + 2>/dev/null
  return 0
}
_osrc_hub_guarded() { # <lock-dir or ""> <cmd...>: the command in its own process, with a guard and a time limit
  local lk="$1" max="${OSRC_HUB_EXPORT_MAX:-600}" me w beat rc; shift
  case "$max" in ''|*[!0-9]*|0) max=600 ;; esac
  me="$(exec sh -c 'echo $PPID')"
  # Both start from a shell of their own: a caller killed between the two leaves no command without a guard.
  # Each gets its own process group (set -m), so the guard can end the command's group and is not in it.
  ( set -m
    ( "$@" ) </dev/null & w=$!
    _osrc_hub_guard "$w" "$me" "$max" "$lk" </dev/null >/dev/null 2>&1 & beat=$!
    set +m
    wait "$w" 2>/dev/null; rc=$?
    [ "$rc" -le 128 ] || echo "hub export: stopped before it finished (it may run for ${max} s, OSRC_HUB_EXPORT_MAX)" >&2
    # An ended export: its guard is still busy with the children, so let it finish (2 s).
    [ "$rc" -gt 128 ] || kill "$beat" 2>/dev/null; wait "$beat" 2>/dev/null   # reap it, or bash 3.2 prints "Terminated" into the export
    exit "$rc" ) & w=$!
  while :; do wait "$w" 2>/dev/null; rc=$?; kill -0 "$w" 2>/dev/null || break; done   # a trapped signal ends `wait` early
  return "$rc"
}
_osrc_hub_single_flight() {
  local key="$1" d; d="$(_osrc_hub_flight_dir)"; local lk out start pid rc age me m m0 seen=0 miss=0
  local wait="${OSRC_HUB_EXPORT_WAIT:-180}" stale="${OSRC_HUB_EXPORT_STALE:-60}" reuse="${OSRC_HUB_EXPORT_REUSE:-0}"; shift
  case "$wait" in ''|*[!0-9]*) wait=180 ;; esac; case "$stale" in ''|*[!0-9]*) stale=60 ;; esac
  lk="$d/$key.lock"; out="$d/$key.json"; start="$(date +%s)"
  { [ ! -L "$OSRC_HOME/hub" ] && [ ! -L "${d%/*}" ] && [ ! -L "$d" ] && mkdir -p "$d" 2>/dev/null; } || { _osrc_hub_guarded "" "$@"; return; }
  case "$reuse" in ''|*[!0-9]*) reuse=0 ;; esac
  if [ "$reuse" -gt 0 ] && [ -s "$out" ] && [ $(( start - $(_osrc_hub_mt "$out") )) -le "$reuse" ]; then cat "$out"; return 0; fi
  me="$(exec sh -c 'echo $PPID')"   # this (sub)shell's pid; bash 3.2 has no BASHPID
  m0="$(_osrc_hub_mt "$out")"
  while :; do
    # First, on every pass: with the folder gone no lock can ever be made, and the takeover below would
    # otherwise retry forever at full speed.
    [ -d "$d" ] || { _osrc_hub_guarded "" "$@"; return; }
    # A follower reuses the result written after it arrived: one that changed since then, even while the
    # next leader runs, or one from this second once the lock is gone.
    if [ "$seen" = 1 ] && [ -f "$out" ]; then m="$(_osrc_hub_mt "$out")"
      if [ "$m" != "$m0" ] || { [ ! -d "$lk" ] && [ "$m" -ge "$start" ]; }; then cat "$out"; return 0; fi
    fi
    # Never over another pid: a caller that stood still for 10 s between the two steps may have lost the lock.
    if _osrc_atomic_mkdir "$lk" && { ( set -C; printf '%s\n' "$me" > "$lk/pid" ) 2>/dev/null || { rmdir "$lk" 2>/dev/null; false; }; }; then
      rc=0; _osrc_hub_guarded "$lk" "$@" > "$out.$me" || rc=$?
      [ "$rc" = 0 ] && [ -s "$out.$me" ] && mv -f "$out.$me" "$out" 2>/dev/null
      [ "$(cat "$lk/pid" 2>/dev/null)" = "$me" ] && rm -rf "$lk" 2>/dev/null   # a lock taken over is not ours
      if [ -f "$out.$me" ]; then [ "$rc" -gt 128 ] || cat "$out.$me"; rm -f "$out.$me"; else cat "$out"; fi
      _osrc_hub_flight_sweep "$d"
      return "$rc"
    fi
    # No lock made and none there: it was just released, or it cannot be made at all (folder not writable,
    # disk full, no safe mkdir). After a few tries this caller exports without one instead of waiting out the clock.
    if [ -d "$lk" ]; then miss=0
    else miss=$((miss + 1)); [ "$miss" -lt 5 ] || { _osrc_hub_guarded "" "$@"; return; }; sleep 0.2 2>/dev/null || sleep 1; continue; fi
    pid="$(cat "$lk/pid" 2>/dev/null)"; age=$(( $(date +%s) - $(_osrc_hub_mt "$lk") ))
    if [ "$age" -gt "$stale" ] || { [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; } || { [ -z "$pid" ] && [ "$age" -gt 10 ]; }; then
      if [ -n "$pid" ]; then m="$stale"; else m=10; fi
      # A leader that is still there may just have woken with the computer: it refreshes its lock within 2 s.
      if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then sleep 5; [ $(( $(date +%s) - $(_osrc_hub_mt "$lk") )) -gt "$stale" ] || continue; fi
      _osrc_lock_break "$lk" "$pid" "$m" || { sleep 0.2 2>/dev/null || sleep 1; continue; }   # another waiter was first
      { [ -z "$pid" ] || kill -0 "$pid" 2>/dev/null; } || rm -f "$out.$pid" 2>/dev/null
      [ ! -d "$lk" ] || sleep 0.2 2>/dev/null || sleep 1; continue
    fi
    if [ $(( $(date +%s) - start )) -ge "$wait" ]; then
      echo "hub export: another export is still running after ${wait} s, so this one stops instead of adding a second. Try again in a minute." >&2; return 75
    fi
    seen=1; sleep 0.4 2>/dev/null || sleep 1
  done
}
# The five-word attention rollup (lib/attention.sh): suites that source hub.sh alone get it here too.
[ -n "${_OSRC_ATTN_JQ:-}" ] || { _osrc_ht_d="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; [ -r "$_osrc_ht_d/attention.sh" ] && . "$_osrc_ht_d/attention.sh"; unset _osrc_ht_d; }
