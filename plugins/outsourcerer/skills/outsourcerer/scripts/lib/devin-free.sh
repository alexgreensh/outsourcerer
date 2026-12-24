# =============================================================================
# lib/devin-free.sh — Devin "is it Free?" proof, the dv launch-id gate, and the rolling free-model rate limit
#
# Free is decided ONLY by the live catalog's exact structured field cost_tier=="Free"
# (never cost_summary text: Fusion rows end in "Sidekick: Free" while the main model
# bills High cost). Moved out of outsourcerer.sh for the engine-size ratchet; the
# catalog helpers (_devin_catalog_raw, _deepseek_effort_suffix, have) stay engine-side
# and resolve at call time.
# =============================================================================

# ---- dv launch id: resolve ONCE, gate exactly that id, launch exactly that id ------------
# route_delegate used to gate RESOLVED_ID (the alias table's target, e.g. swe -> swe-1.7) while
# delegate() re-parsed ORIG and resolved the raw -m token (swe) through the live catalog. The two
# lookups could pick different variants, so a Free id was gated and a paid one launched.
# _OSRC_DV_LAUNCH_FOR keys the id to the -m token it was resolved for: delegate() honours it only
# for that same token, and consumes it (one gated id = one launch), so a later delegate() in the
# same shell with a different -m (a retry, a sibling task) is resolved and gated afresh.
_OSRC_DV_LAUNCH_ID=""; _OSRC_DV_LAUNCH_FOR=""

# _osrc_dv_launch_token -> the -m token delegate()'s parse_model will read from ORIG (parsed in
# a subshell with the SAME parser, so the prediction cannot drift), else route_delegate's MODEL
# (a bare run's runtime default, which delegate() inherits).
_osrc_dv_launch_token() {
  local t
  t="$( parse_model ${ORIG[@]+"${ORIG[@]}"} >/dev/null 2>&1; printf '%s' "${MODEL:-}" )"
  printf '%s' "${t:-${MODEL:-}}"
}

# _osrc_dv_launch_prepare -> sets _OSRC_DV_LAUNCH_ID to the exact id the dv lane will launch for
# this route: a bg pin launches verbatim, everything else through _devin_resolve_model. Called by
# route_delegate right before the spend gate; delegate() launches this id without re-resolving.
_osrc_dv_launch_prepare() {
  local tok; tok="$(_osrc_dv_launch_token)"; _OSRC_DV_LAUNCH_FOR="$tok"
  if [ "${_OSRC_PIN_DISP:-}" = devin ]; then _OSRC_DV_LAUNCH_ID="$tok"
  else _OSRC_DV_LAUNCH_ID="$(_devin_resolve_model "$tok" 2>/dev/null)"; fi
}

# _osrc_dv_launch_id <token> -> sets _OSRC_DV_ID for delegate(): the route's gated id when
# route_delegate prepared one; otherwise (a launch that never went through route_delegate's
# gate, e.g. the cc -> Devin self-heal) resolve now and spend-gate THAT exact id before launch.
_osrc_dv_launch_id() {
  _OSRC_DV_ID=""
  [ -n "$_OSRC_DV_LAUNCH_ID" ] && [ "${1:-}" = "$_OSRC_DV_LAUNCH_FOR" ] && _OSRC_DV_ID="$_OSRC_DV_LAUNCH_ID"
  _OSRC_DV_LAUNCH_ID=""; _OSRC_DV_LAUNCH_FOR=""
  [ -n "$_OSRC_DV_ID" ] && return 0
  if [ "${_OSRC_PIN_DISP:-}" = devin ]; then _OSRC_DV_ID="${1:-}"
  else _OSRC_DV_ID="$(_devin_resolve_model "${1:-}")"; fi
  _exclude_refuse_resolved "${1:-}" "$_OSRC_DV_ID"   # an excluded id is refused before any spend prompt
  _osrc_spend_gate dv "$_OSRC_DV_ID" devin "Devin launch outside the routed gate"
}


# _devin_catalog_free_set -> sets _OSRC_CAT_FREE_SET (space-padded, normalized: lowercase, vendor/
# and date stamp stripped, dots folded) in the CALLER's shell. Built from _devin_catalog_free_ids,
# the spend gate's own extractor, so both share ONE freshness rule (only a fresh catalog proves
# Free) and one mtime-keyed parse. Call it directly, never through $( ): the memo lives in the
# caller. Offline or OSRC_FREE_CATALOG_CHECK=0 -> " " (fail closed: nothing catalog-Free).
_OSRC_CAT_FREE_SET=" "; _OSRC_CAT_FREE_SRC=""; _OSRC_CAT_FREE_SET_MEMO=" "
_devin_catalog_free_set() {
  _OSRC_CAT_FREE_SET=" "
  _devin_free_ids_get || return 0
  [ -n "$_OSRC_CAT_FREE_SRC" ] && [ "$_OSRC_CAT_FREE_SRC" = "x$_OSRC_DV_FREE_IDS" ] && { _OSRC_CAT_FREE_SET="$_OSRC_CAT_FREE_SET_MEMO"; return 0; }
  _OSRC_CAT_FREE_SET=" $(printf '%s' "$_OSRC_DV_FREE_IDS" | tr ' ' '\n' | tr '[:upper:]' '[:lower:]' \
    | sed -E 's#^[^/]*/##; s/-[0-9]{6,}$//; s/\./-/g' | tr '\n' ' ') "
  _OSRC_CAT_FREE_SRC="x$_OSRC_DV_FREE_IDS"; _OSRC_CAT_FREE_SET_MEMO="$_OSRC_CAT_FREE_SET"
}

# A launchable id for a truly-Free model (exact cost_tier=Free, no daily quota) discovered
# from the catalog — the right escape-hatch to probe when the shared plan bucket is spent.
# Budget lanes partition first, then newest mainline Free -high variant, then the
# strongest/newest Free id. Empty when unavailable.
_devin_first_catalog_free_model() {
  [ "${OSRC_FREE_CATALOG_CHECK:-1}" = "1" ] || { printf ''; return; }
  local raw; raw="$(_devin_catalog_raw 2>/dev/null)" || raw=""
  [ -n "$raw" ] || { printf ''; return; }
  jq -r '
    def isfree(o): (((o.cost_tier | strings) // "") | ascii_downcase) == "free";
    def uidok(s): ((s|type) == "string") and (s|test("^[A-Za-z0-9._/-]+$"));
    def vernums: [ scan("[0-9]+") | tonumber ];
    def tiernum: if (.model_uid|endswith("-max")) then 5
      elif (.model_uid|endswith("-xhigh")) then 4
      elif (.model_uid|endswith("-high")) then 3
      elif (.model_uid|endswith("-medium")) then 2
      elif (.model_uid|endswith("-low")) then 1 else 0 end;
    def nonbudget: (.model_uid|ascii_downcase|test("flash|fast|lightning")|not);
    def best:
      ( (map(select(nonbudget))) as $nb | (if ($nb|length)>0 then $nb else . end)
        | sort_by([(.model_uid|vernums), tiernum]) | reverse | .[0].model_uid );
    # Budget lanes partition FIRST (flash/fast/lightning never outrank mainline), then
    # newest mainline -high, then strongest remaining. No family-id preference: a bare
    # family id is no more launchable than a variant id, and preferring it inverted the
    # documented version order whenever an old all-free family coexisted with a newer
    # mixed one (Neon + GLM review findings).
    ([ .families[]?.variants[]? | select(isfree(.) and uidok(.model_uid)) ]) as $free
    | ([ $free[] | select(nonbudget) ]) as $nb
    | (if ($nb | length) > 0 then $nb else $free end) as $pool
    | (([$pool[] | select(.model_uid|endswith("-high"))] | best) // ($pool | best) // empty)
  ' 2>/dev/null <<<"$raw"
}


# _devin_resolve_dynamic <token> -> a launchable Devin variant resolved from the LIVE catalog, or
# empty if unresolvable/offline. This is what lets a NEW or renamed Devin model work with no
# hand-edited table: an exact variant id passes through; a family id or short alias (glm/deepseek/
# kimi/swe...) resolves to the effort-appropriate variant, COST-AWARE (prefers Free/plan-included,
# skips paid *-lightning/*-fast and *-max unless the run's effort asks) and VERSION-AWARE (newest
# family wins for an ambiguous alias). Effort folds via _deepseek_effort_suffix (low|high|max).
#
# Deliberately matches on family_uid ONLY, never on the catalog's `aliases`. Devin's own aliases are
# not cost-safe: live, `swe` is an alias of the PAID swe-1.7-lightning family ($2.5/$12.5 MTok)
# while the free swe-1.7 family carries no alias at all. Resolving by family prefix + cost rank
# picks the free rung; honoring the alias would silently bill.
_devin_resolve_dynamic() {
  local tok="${1:-}" eff cat
  [ -n "$tok" ] || return 1
  have jq || return 1
  [ "${OSRC_DEVIN_DYNAMIC_RESOLVE:-1}" = "0" ] && return 1    # escape hatch -> static path only
  [ "${OSRC_CATALOG_VALIDATE:-1}" = "0" ] && return 1         # same knob that skips the live catalog gate
  eff="$(_deepseek_effort_suffix)"
  cat="$(_devin_catalog_raw)"; [ -n "$cat" ] || return 1
  # costrank reads ONLY exact cost_tier=Free. cost_summary is not a cost authority: Fusion rows
  # end with "Sidekick: Free" while the main model is still High cost, so matching that text would
  # rank a paid Fusion id as free.
  printf '%s' "$cat" | jq -r --arg tok "$tok" --arg eff "$eff" '
    def vernums: [ scan("[0-9]+") | tonumber ];
    def costrank: if (((.cost_tier | strings) // "") | ascii_downcase) == "free" then 0 else 1 end;
    # Exact-match normalization must mirror the spend gate (lowercase, dots folded) and
    # return the catalog exact uid — a case/dot variation that bypassed the gate check
    # but resolved to a DIFFERENT paid variant was the end-to-end spend bypass (Neon,
    # verified end-to-end).
    def keyify(s): (s | ascii_downcase | gsub("\\.";"-"));
    ( [ .families[]?.variants[]?.model_uid ] ) as $allvars
    | ( $allvars | map(keyify(.)) | index(keyify($tok)) ) as $exactidx
    | if $exactidx != null then $allvars[$exactidx]
      else
        ( [ .families[]?
            | select( keyify(.family_uid) == keyify($tok)
                      or (keyify(.family_uid) | startswith(keyify($tok)+"-")) ) ] ) as $fams
        | if ($fams|length)==0 then ""
          else
            ( ($fams | map(select(.family_uid | test("flash|fast|lightning";"i")|not))) as $nf
              | (if ($nf|length)>0 then $nf else $fams end) ) as $cand
            # An unversioned family alias prefers a family that still HAS a Free variant:
            # when a promo ends on the newest generation, `swe` must resolve to the Free
            # older generation rather than silently landing on the paid newest one (Neon).
            # Explicit paid pins are unaffected — they hit the exact-match branch above.
            | ( ($cand | map(select([(.variants // [])[]? | select(costrank == 0)] | length > 0))) as $cfam
                | (if ($cfam|length)>0 then $cfam else $cand end) ) as $pool
            | ( $pool | sort_by(.family_uid|vernums) | reverse | .[0] ) as $fam
            | ( ($fam.variants // []) | map(select(.model_uid | test("-(1m|none)$";"i")|not)) ) as $vars
            | if ($vars|length)==0 then ""
              else
                # Cost outranks effort: the effort-suffix filter running FIRST let a paid -high
                # win over a free -max in the same family (eff defaults to high), so a bare alias
                # resolved onto a paid variant although a free one existed. Effort is only a
                # tiebreak within the same cost class (advisory on the Devin lane anyway).
                ( $vars | sort_by([ costrank,
                                    (if (.model_uid | endswith("-"+$eff)) then 0 else 1 end),
                                    (.model_uid|length) ]) | .[0].model_uid )
              end
          end
      end' 2>/dev/null
}

# _devin_is_free_model <devin-id> -> rc0 if it runs on Devin's plan-INCLUDED (free) tier, so a
# "0% remaining" paid-ACU figure must not be read as blocking it. A LABEL for the dispatch banner,
# the failure classifier and the plan meter; it gates no spend (that is _osrc_devin_free_for_spend).
# The live catalog decides (cost_tier=Free, exact variant or an all-Free family id). With no fresh
# catalog the label follows the spend gate's own offline rule, so the two can never disagree. No
# model name is kept here: a name that was free once is not free after a re-pricing.
_devin_is_free_model() {
  local t norm; t="$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]')"
  _devin_plan_pro_only "$t" observed && return 1   # a recorded Devin Free plan cannot run it at all (#95, lib/devin-plan.sh)
  _devin_free_ids_get || { _osrc_devin_free_for_spend "$t"; return; }
  norm="$(printf '%s' "$t" | sed -E 's#^[^/]*/##; s/-[0-9]{6,}$//; s/\./-/g')"
  _devin_catalog_free_set
  case "$_OSRC_CAT_FREE_SET" in *" $norm "*) return 0 ;; esac
  return 1
}

# _devin_saved_catalog_denies <id> -> rc0 when a Devin catalog is saved on disk, at any age, and does
# not mark this exact id Free. An old catalog never proves Free, but it is enough to stop a probe.
_devin_saved_catalog_denies() {
  local rawf; rawf="$(_devin_catalog_rawf 2>/dev/null)" && [ -f "$rawf" ] || return 1
  ! jq -e --arg id "$1" 'any(.families[]?.variants[]?; .model_uid == $id and (((.cost_tier | strings) // "") | ascii_downcase) == "free")' "$rawf" >/dev/null 2>&1
}

# _devin_probe_pick <preferred...> -> the first health-probe model that is NOT excluded (#45) and is
# PROVEN free to request: a probe asks no consent, so it needs the spend gate's own proof
# (_osrc_devin_free_for_spend). Order: the preferred ids, the lane's live Free default, every other
# live Free id. Offline: the gate's two offline ids, and only when no saved catalog contradicts them.
# rc1 when nothing is proven: the caller sends no request.
_devin_probe_pick() {
  local c skip="${OSRC_DEVIN_PROBE_SKIP:-}" live=0 more="swe-2-high swe-2-flash-high" pro=""
  # Doctor re-probes a Pro-only id on a recorded Free plan, because only that answer shows an upgrade.
  [ "${OSRC_DEVIN_PLAN_REPROBE:-0}" = 1 ] && _devin_plan_free && pro="$_DEVIN_PLAN_PRO_ONLY"
  if _devin_free_ids_get; then live=1; more="$(_devin_default_free_model 2>/dev/null) $_OSRC_DV_FREE_IDS"; fi
  for c in "$@" $pro $more; do
    [ -n "$c" ] || continue
    [ -n "$skip" ] && [ "$(printf '%s' "$c" | tr '[:upper:]._' '[:lower:]--')" = "$skip" ] && continue
    _model_excluded "$c" && continue
    [ "${OSRC_DEVIN_PLAN_REPROBE:-0}" = 1 ] || ! _devin_plan_pro_only "$c" || continue   # Free plan: skip Pro-only ids; doctor re-probes them
    _osrc_devin_free_for_spend "$c" || continue
    [ "$live" = 1 ] || ! _devin_saved_catalog_denies "$c" || continue
    printf '%s' "$c"; return 0
  done
  return 1
}
# _devin_free_own_quota <model> <text> -> rc0 when a free model's refusal names ITS OWN weekly/free
# quota as spent (moved from the engine; the probe classifier and post-hoc classify both call it).
_devin_free_own_quota() { # <model> <text>
  local model="${1:-}" text="${2:-}" normalized
  _devin_is_free_model "$model" || return 1
  normalized="$(printf '%s' "$model" | tr '._' '--')"
  grep -qiE "(weekly|free)[ -]?(usage[ -]?)?quota.{0,80}(${model//./\\.}|$normalized)|(${model//./\\.}|$normalized).{0,80}(weekly|free)[ -]?(usage[ -]?)?quota" <<<"$text" \
    && grep -qiE 'exhausted|depleted|exceeded|0%[[:space:]]*(remaining|left)' <<<"$text"
}

# Devin's ROLLING free-model rate limit — a THIRD refusal family, distinct from both the paid ACU
# balance (_DEVIN_QUOTA_RE) and the shared daily/weekly plan bucket (_DEVIN_PLAN_QUOTA_RE). Real
# wording observed from Devin:
#   Error: Agent error: Reached free model rate limit. Upgrade to Max for higher limits, or switch
#   to a different model. Your limit will reset in 20 minutes (at 21:01 UTC).: {
#     "cognition.ai/errorKind": "unavailable",
#     "cognition.ai/retryable": true
#   }
# It is a REAL limit — short, rolling, retryable — shared by every free swe model (one bucket), so
# the sibling probe-then-decide of _devin_plan_quota_block is skipped on purpose: a probe would
# just spend the same window to confirm what Devin already stated. Checked BEFORE
# _devin_quota_refusal at the failure site: the bare "rate limit" token trips the ACU family,
# which mislabels this as a paid-balance mis-gate.
_DEVIN_FREE_RATE_LIMIT_RE='reached[[:space:]]+(the[[:space:]]+)?free[ -]?model[[:space:]]+rate[ -]?limit'
# Post-hoc job-log evidence is stricter than the stderr-family regex above: the block's own marker
# line exists only after delegate() saw the refusal in captured stderr, and the anchored Error line
# is Devin's own refusal shape. A merely quoted mention of the wording matches neither.
_DEVIN_FREE_RATE_LIMIT_MARKER_RE='^>>> \[devin free rate limit\] Devin refused'
# _devin_free_rate_limit_prepare_line -> sets _DEVIN_FREE_RATE_LIMIT_LINE_CLEAN to one log line
# with terminal decoration removed: CSI colour/control sequences, trailing CR, and leading whitespace.
# Pure bash so post-hoc classify can check every failed job before paying for its metadata reads.
_devin_free_rate_limit_prepare_line() {
  local rest="${1%$'\r'}" out="" prefix csi esc
  esc=$'\033'; csi="${esc}["
  while [[ $rest == *"$csi"* ]]; do
    prefix=${rest%%"$csi"*}
    out+=$prefix
    rest=${rest:${#prefix}}
    rest=${rest#"$csi"}
    while [[ $rest == [0-9\;]* ]]; do rest=${rest#?}; done
    [[ $rest == [A-Za-z]* ]] && rest=${rest#?}
  done
  out+=$rest
  while [[ $out == [[:space:]]* ]]; do out=${out#?}; done
  _DEVIN_FREE_RATE_LIMIT_LINE_CLEAN="$out"
}
# _devin_free_rate_limit_confirmed_log <lines> -> rc0 when post-hoc log lines carry that definitive
# evidence, never the bare family wording wherever it happens to appear in a failed job's output.
# The refusal line is anchored only after the terminal-decoration strip above, so colour or indentation
# does not hide Devin's own words. Pure bash: no forked grep/sed pipeline on the ordinary no-hit path.
_devin_free_rate_limit_confirmed_log() {
  local lines="$1" line
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      '>>> [devin free rate limit] Devin refused'*) return 0 ;;
    esac
    _devin_free_rate_limit_prepare_line "$line"
    case "$_DEVIN_FREE_RATE_LIMIT_LINE_CLEAN" in
      'Error: Agent error: Reached free model rate limit'*) return 0 ;;
    esac
  done <<< "$lines"
  return 1
}
# _devin_free_rate_limited <errfile> -> rc0 if the captured Devin stderr shows the rolling
# free-model rate limit.
_devin_free_rate_limited() {
  local f="${1:-}"; [ -n "$f" ] && [ -s "$f" ] || return 1
  grep -qiE "$_DEVIN_FREE_RATE_LIMIT_RE" "$f" 2>/dev/null
}
# _devin_free_rate_limit_line <errfile> -> Devin's first matching line, ANSI-stripped and trimmed
# (same self-resolving-telemetry role as _devin_quota_refusal_line).
_devin_free_rate_limit_line() {
  local f="${1:-}"; [ -n "$f" ] && [ -s "$f" ] || return 0
  local esc; esc="$(printf '\033')"
  grep -iE "$_DEVIN_FREE_RATE_LIMIT_RE" "$f" 2>/dev/null | head -1 | tr -d '\r' \
    | sed -E "s/${esc}\\[[0-9;]*[A-Za-z]//g; s/^[[:space:]]+//" | cut -c1-200
}
# _devin_free_rate_limit_reset_secs <errfile> -> seconds to Devin's STATED reset, or empty when the
# refusal carried nothing parseable. Devin states the reset twice in one refusal; BOTH are read —
# from the refusal LINE itself, so an unrelated "(at HH:MM UTC)" on another stderr line can never
# be mistaken for the reset. The absolute "(at HH:MM[:SS] UTC)" is preferred because it is exact
# (a rounded duration drifts), but only while it AGREES with the "reset in N ..." duration: a stale
# or just-passed clock rolls to the NEXT occurrence (up to +1 day), so a clock overshooting the
# stated duration by more than ~10 minutes is wrong and the duration wins. HH:MM:SS is extracted
# but rejected by the shared clock parser — the duration covers it. A stated window past ~6h is
# implausible for a rolling limit (the shared parser's 8-day cap is far too wide here) and falls
# back to the caller's labeled estimate. Never guessed: unparseable -> empty -> estimate.
_devin_free_rate_limit_reset_secs() {
  local f="${1:-}" line="" cphr="" dphr="" csecs="" dsecs="" secs=""
  [ -n "$f" ] && [ -s "$f" ] || return 0
  line="$(tr -d '\r' < "$f" 2>/dev/null | grep -iE "$_DEVIN_FREE_RATE_LIMIT_RE" | head -1)"
  [ -n "$line" ] || return 0
  cphr="$(printf '%s' "$line" | grep -oiE '\(at[[:space:]]+[0-9]{1,2}:[0-9]{2}(:[0-9]{2})?[[:space:]]*utc[[:space:]]*\)' | head -1 \
    | sed -E 's/^\(at[[:space:]]+/resets at /; s/\)[[:space:]]*$//')"
  dphr="$(printf '%s' "$line" | grep -oiE 'reset[[:space:]]+in[[:space:]]+[^.,;)]{1,50}' | head -1 \
    | sed -E 's/[[:space:]]+$//')"
  [ -n "$cphr" ] && csecs="$(_devin_plan_quota_reset_secs "$cphr")"
  [ -n "$dphr" ] && dsecs="$(_devin_plan_quota_reset_secs "$dphr")"
  if [ -n "$csecs" ] && [ -n "$dsecs" ]; then
    # Both stated: the clock is exact when it agrees with the duration; a clock that overshoots it
    # by >10m is a stale or just-passed reading that rolled to tomorrow — the duration is the truth.
    if [ "$csecs" -le "$dsecs" ] || [ $(( csecs - dsecs )) -le 600 ]; then secs="$csecs"; else secs="$dsecs"; fi
  elif [ -n "$csecs" ]; then secs="$csecs"
  elif [ -n "$dsecs" ]; then secs="$dsecs"
  fi
  case "$secs" in ''|*[!0-9]*) return 0 ;; esac
  [ "$secs" -le 21600 ] || return 0   # a rolling limit never states >6h — treat as unparseable
  printf '%s' "$secs"
}
# _devin_free_rate_limit_block <errfile> <model> <off-devin-advice> [probed]
# The one honest response to the rolling free-model rate limit, shared by the free-tier and paid
# failure branches. NO probe-then-decide (unlike _devin_plan_quota_block): Devin's own wording
# already states the bucket is shared by the free models, so spending a sibling request only
# burns the same window. Marks the dv lane down for Devin's stated reset (the authoritative mark:
# explicit TTL + reason + evidence) so the dispatch gate and fallback shortlist stop feeding Devin
# until then — unless an unexpired LONGER mark already covers the window, which it keeps (a
# minutes-long rolling limit must never truncate a confirmed daily-quota park). Only when Devin
# gave nothing parseable does the window fall back to a short ESTIMATE
# (OSRC_DEVIN_RATE_LIMIT_DOWN_TTL, default 1200s) and SAYS so; `posture reset` clears early.
_devin_free_rate_limit_block() {
  local f="${1:-}" model="${2:-}" advice="${3:-}" _rl_np="No sibling swe model was probed: every free model shares this bucket"
  [ -n "${4:-}" ] && _rl_np=""   # 4th arg: the caller already probed a sibling (plan-quota block)
  local _rl_line _rl_secs="" _rl_ttl="${OSRC_DEVIN_RATE_LIMIT_DOWN_TTL:-1200}" _rl_reset
  case "$_rl_ttl" in ''|*[!0-9]*) _rl_ttl=1200 ;; esac
  _rl_line="$(_devin_free_rate_limit_line "$f")"
  _rl_secs="$(_devin_free_rate_limit_reset_secs "$f")"
  if [ -n "$_rl_secs" ]; then
    _rl_ttl=$(( _rl_secs + 60 ))
    _rl_reset="Devin's stated reset is $(_epoch_local $(( $(date +%s) + _rl_secs )) ) local time."
  else
    _rl_reset="Devin gave no parseable reset time in this refusal; the live figure is at https://app.devin.ai/settings/usage."
  fi
  printf '>>> [devin free rate limit] Devin refused "%s" with its rolling FREE-MODEL rate limit — a real, short, RETRYABLE limit shared by ALL free swe models (one bucket), separate from the paid ACU balance and the daily plan quota. %s %s\n' "$model" "$_rl_reset" "$advice" >&2
  [ -n "$_rl_line" ] && printf '>>> [devin free rate limit] Devin'\''s exact wording (for tightening this detector): %s\n' "$_rl_line" >&2
  # Keep-longer, enforced BEFORE the authoritative re-mark: an unexpired LONGER mark (an 11h
  # confirmed plan-quota park, or an earlier longer rate-limit window) already covers this window —
  # replacing it as a unit would cut its TTL and erase the reason/evidence that justify it. The
  # mark below is the authoritative form (explicit TTL + reason), which _lane_down_mark's own
  # keep-longer cannot demote; the comparison must happen here. The ESTIMATE path is doubly bound
  # by this: the 1200s fallback is our guess, not a provider-stated reset, so it must never shorten
  # a confirmed window either. Extending still works (the else branch fires when our until is later).
  if ! _devin_free_rate_limit_mark "$_rl_ttl" "${_rl_line:-}"; then
    printf '>>> [devin free rate limit] dv lane keeps its existing LONGER down mark (%s remaining: %s) — this shorter window rides inside it. Dispatch + fallback skip Devin until then.\n' "$(_lane_down_remaining dv)" "$(_lane_down_reason dv)" >&2
  else
    if [ -n "$_rl_secs" ]; then
      printf '>>> [devin free rate limit] dv lane marked DOWN for %s, until Devin'\''s stated reset (clear early with: %s posture reset). Dispatch + fallback skip Devin until then.%s\n' "$(_fmt_secs_human "$_rl_ttl")" "$0" "${_rl_np:+ $_rl_np, so a probe could only spend the same window.}" >&2
    else
      printf '>>> [devin free rate limit] dv lane marked DOWN for ~%s (an ESTIMATE: no parseable reset in the refusal; override OSRC_DEVIN_RATE_LIMIT_DOWN_TTL, clear early with: %s posture reset). Dispatch + fallback skip Devin until then.%s\n' "$(_fmt_secs_human "$_rl_ttl")" "$0" "${_rl_np:+ $_rl_np.}" >&2
    fi
  fi
  local _rl_fo="free-model rate limit (shared rolling swe bucket"
  [ -n "$_rl_secs" ] && _rl_fo="$_rl_fo; resets in $(_fmt_secs_human "$_rl_secs")"
  _failover_signal_write dv "$model" confirmed "$_rl_fo)" "$_rl_secs"
  # NO _quota_note_refusal here (deliberate difference from _devin_plan_quota_block): a minutes-long
  # rolling window says nothing about the DAILY cap, so reconciling one would park the model until
  # the next daily reset — far longer than Devin asked. The lane-down mark above covers the stated
  # window on its own.
  return 0
}

# _devin_free_rate_limit_paid_block <errfile> <model>
# Paid-accounting branch wrapper. The advice stays neutral about WHY the free bucket gated this
# run: _dv_free=0 covers both a genuinely paid model AND a plan-included one the spend gate billed
# as metered, so "a paid model" would misstate the second case.
_devin_free_rate_limit_paid_block() {
  _devin_free_rate_limit_block "$1" "$2" \
    "this run was not on the free tier by outsourcerer's accounting, yet Devin still gated it with the rolling free-model bucket — retry \"$2\" after the reset, or check https://app.devin.ai/settings/usage."
}

# _devin_free_rate_limit_mark <ttl> <evidence-line> -> rc0 after marking dv down for <ttl> as the
# rolling free-model rate limit; rc1 (nothing written) when an unexpired LONGER mark already covers
# that window and is kept. Shared by the dispatch block above and the doctor verdict below.
_devin_free_rate_limit_mark() {
  local cur; cur="$(_posture_get dv down 2>/dev/null)"
  case "$cur" in ''|*[!0-9]*) cur=0 ;; esac
  [ "$cur" -gt $(( $(date +%s) + ${1:-0} )) ] && return 1
  _lane_down_mark dv "${1:-}" "free model rate limit" "${2:-}" || true
  return 0
}

# _devin_rate_limit_ttl <errfile> -> sets _DEVIN_RL_SECS (Devin's stated reset, may be empty) and
# _DEVIN_RL_TTL (that + 60s of slack, or the labeled estimate OSRC_DEVIN_RATE_LIMIT_DOWN_TTL).
_devin_rate_limit_ttl() {
  _DEVIN_RL_SECS="$(_devin_free_rate_limit_reset_secs "${1:-}")"; _DEVIN_RL_TTL="${OSRC_DEVIN_RATE_LIMIT_DOWN_TTL:-1200}"
  case "$_DEVIN_RL_TTL" in ''|*[!0-9]*) _DEVIN_RL_TTL=1200 ;; esac
  [ -n "$_DEVIN_RL_SECS" ] && _DEVIN_RL_TTL=$(( _DEVIN_RL_SECS + 60 ))
  return 0
}

# _devin_doctor_rate_limited <probe-output> -> doctor's line when its own free probe hit the rolling
# free-model rate limit. Before this the verdict was down-error ("UNCONFIRMED ... did not time out"),
# which hid a real, stated, retryable limit. Parks dv for Devin's stated window (same keep-longer
# rule as dispatch) so `doctor` and dispatch agree; no failover signal, since no job was refused.
_devin_doctor_rate_limited() {
  local f line when
  _mkdir_private "$OSRC_HOME" >/dev/null 2>&1 || return 0
  f="$(_lane_probe_file dv-doctor)"; { umask 077; printf '%s\n' "${1:-}" > "$f"; } 2>/dev/null
  line="$(_devin_free_rate_limit_line "$f")"; _devin_rate_limit_ttl "$f"; rm -f "$f" 2>/dev/null
  if [ -n "$_DEVIN_RL_SECS" ]; then when="resets in $(_fmt_secs_human "$_DEVIN_RL_SECS") ($(_epoch_local $(( $(date +%s) + _DEVIN_RL_SECS ))) local)"
  else when="no parseable reset, so ~$(_fmt_secs_human "$_DEVIN_RL_TTL") is an ESTIMATE (OSRC_DEVIN_RATE_LIMIT_DOWN_TTL)"; fi
  echo "  Devin free model: RATE-LIMITED — Devin's rolling free-model rate limit, shared by every free model: a real, retryable limit, not an outage and not the daily plan quota; $when"
  [ -n "$line" ] && echo "    Devin's wording: $line"
  if _devin_free_rate_limit_mark "$_DEVIN_RL_TTL" "$line"; then
    echo "    dv lane marked down for $(_fmt_secs_human "$_DEVIN_RL_TTL") so dispatch skips Devin until then (clear early with: $0 posture reset)"
  else
    echo "    dv lane keeps its existing longer down mark ($(_lane_down_remaining dv) remaining: $(_lane_down_reason dv))"
  fi
}

# _devin_plan_probe_rate_limited <probe-model> <advice> -> the plan-quota block's sibling probe was
# refused by the rolling free-model rate limit, not by the plan quota. That does NOT confirm the
# shared daily bucket is spent, so the day-long quota park is wrong; the lane is parked only for the
# rate limit's own stated window, through the same block dispatch uses (read off the probe output).
_devin_plan_probe_rate_limited() {
  printf '>>> [devin plan quota] probe: free model "%s" hit the rolling FREE-MODEL RATE LIMIT, not the plan quota, so the shared daily/weekly bucket is NOT confirmed spent. Parking dv only for the rate limit'\''s own window.\n' "${1:-}" >&2
  _devin_free_rate_limit_block "$(_lane_probe_file dv)" "${1:-}" "${2:-}" probed
}

# _devin_free_rate_limit_classify_job <lane> <model> <rawtail> -> rc0 after printing the
# lane-block verdict when a failed Devin job carries definitive rolling-rate-limit
# evidence, whether or not the model is proven Free. The post-hoc evidence bar is stricter than
# the generic quota prose scan: only the block's own marker (a >>> line, so the filtered quota
# scan never sees it) or Devin's anchored refusal line counts; quoted prose does not.
_devin_free_rate_limit_classify_job() {
  local lane="${1:-}" model="${2:-}" rawtail="${3:-}"
  case "$lane" in devin|dv) ;; *) return 1 ;; esac
  if _devin_free_rate_limit_confirmed_log "$rawtail"; then
    printf 'RETRY-DIFFERENT-LANE\tfree-model-rate-limited'
    return 0
  fi
  return 1
}



# The THIRD refusal family: neither balance is spent — the current PLAN simply may not use the
# model. The devin CLI (3000.15.x, Free plan) answers with "Error: Upgrade to Pro to access this
# model (https://devin.ai/pricing)" for glm-5.2 / swe-2-high / swe-2-flash-high / swe-2-flash-medium
# (#95). Distinct from both quota families: a reset changes nothing, and it is not a paid-ACU
# mis-gate — the model genuinely is plan-gated, so the honest message names the tier, not a retry.
# Kept tight to Devin's observed wording: an invented "not on your plan" phrasing would be an
# unverified claim about a message never seen. Consulted only after a Devin run already FAILED,
# same contract as the two quota matchers. Lives lib-side (engine-size budget).
_DEVIN_PLAN_TIER_RE='upgrade[[:space:]]+(your[[:space:]]+plan[[:space:]]+)?to[[:space:]]+pro([[:space:]]+to[[:space:]]+access([[:space:]]+this[[:space:]]+model)?)?'
# _devin_plan_tier_refusal <errfile> -> rc0 if the captured Devin stderr is a plan-tier refusal.
_devin_plan_tier_refusal() {
  local f="${1:-}"; [ -n "$f" ] && [ -s "$f" ] || return 1
  grep -qiE "$_DEVIN_PLAN_TIER_RE" "$f" 2>/dev/null
}
# _devin_plan_tier_line <errfile> -> Devin's first matching line, ANSI-stripped and trimmed (same
# self-resolving-telemetry role as the quota line extractors).
_devin_plan_tier_line() {
  local f="${1:-}"; [ -n "$f" ] && [ -s "$f" ] || return 0
  local esc; esc="$(printf '\033')"
  grep -iE "$_DEVIN_PLAN_TIER_RE" "$f" 2>/dev/null | head -1 | tr -d '\r' \
    | sed -E "s/${esc}\\[[0-9;]*[A-Za-z]//g; s/^[[:space:]]+//" | cut -c1-200
}
# _devin_plan_tier_note <model> <errfile> -> dispatch-time guidance for a plan-tier refusal: records
# the Free plan (lib/devin-plan.sh), then either announces the one Free-plan retry (unpinned job) or
# names the tier, quotes Devin's line and gives the model the Free plan serves (pinned -m: no swap).
# swe-2-flash as "what works on Free" is Devin's own observed behaviour (#95), not a spend claim:
# any launch of it still goes through the spend gate.
_devin_plan_tier_note() {
  _devin_plan_record_free "${1:-}"
  local fb
  if [ -z "${_OSRC_DV_PLAN_RETRIED:-}" ] && ! _devin_plan_pinned && fb="$(_devin_plan_fallback_model)"; then
    printf '>>> [plan-tier] Devin refused "%s" (%s): your Devin plan is Free and does not serve it; retrying once on "%s", which the Free plan serves.\n' "${1:-}" "$(_devin_plan_tier_line "${2:-}")" "$fb" >&2
    return 0
  fi
  printf '>>> [plan-tier] Devin refused "%s": %s — the model is not available on your current Devin plan. This is a plan tier, not a quota or an outage, so retrying it will fail the same way. %s\n' "${1:-}" "$(_devin_plan_tier_line "${2:-}")" "$(_devin_plan_alt_hint)" >&2
}
_OSRC_LIBEND_DEVINFREE=1   # last line: the loader proves this lib loaded whole (_osrc_spend_libs_ok)
