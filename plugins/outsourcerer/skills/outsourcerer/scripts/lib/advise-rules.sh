# shellcheck shell=bash
# lib/advise-rules.sh: the rules `advise` ranks by, kept apart from the command that prints them:
#   * which benchmark field a task is scored on when the usual one is empty in the feed;
#   * which lanes cost no cash here (a plan the user already pays for) and which bill per use;
#   * the order qualifiers are picked in.
#
# OSRC_ADVISE_PLAN_FIRST (default 1): a qualifying model on a plan you already pay for beats
# every pay-per-use one, whatever its list price, because its marginal cost is $0. Set 0 to rank
# plans at list price against cash lanes instead. A plan lane at its usage limit is dropped
# before ranking (OSRC_LANE_LIMIT_PCT), so this never pushes work onto an exhausted plan.
# Defines functions and awk programs only. Bash 3.2 safe.

_adv_plan_first() { [ "${OSRC_ADVISE_PLAN_FIRST:-1}" != "0" ]; }

# _bench_live_field <category> -> the field to score this category on, given what the cached feed
# really carries: the category's own index, else coding_agent_index, else intelligence_index. A
# field counts when it is filled in on at least half as many rows as the fullest of the three.
# No cache or nothing filled in -> the category's own index (every candidate is then unmeasured).
_bench_live_field() {
  local own f; own="$(_bench_score_field "$1")"
  if [ -f "$OSRC_BENCH_JSON" ] && have jq; then
    f="$(jq -r --arg own "$own" '
      .data as $d
      | (if $own == "intelligence_index" then [$own] else [$own, "coding_agent_index", "intelligence_index"] end)
      | map({f: ., n: (. as $k | [$d[]? | select(.[$k] | type == "number")] | length)})
      | (map(.n) | max) as $m
      | if $m == 0 then empty else (map(select(.n > 0 and .n * 2 >= $m)) | .[0].f) end' "$OSRC_BENCH_JSON" 2>/dev/null)"
  fi
  printf '%s' "${f:-$own}"
}

# _bench_live_threshold <category> <field> -> the category threshold, or, on a substitute field,
# the intelligence_index one: both substitutes run on that scale, not on coding_index's.
_bench_live_threshold() {
  if [ "$2" = "$(_bench_score_field "$1")" ]; then _bench_threshold_for "$1"
  else printf '%s' "$_THRESH_REASONING"; fi
}

# _adv_bench_slug_rows <pool> -> R|<resolved>|<permaslug> for plan-lane ids the feed lists under
# another spelling (glm-5-3-flash-high -> z-ai/glm-5.3-flash-<date>). Claude ids with no row of
# their own use their family's newest row that is not newer than the id the lane runs.
_adv_bench_slug_rows() {
  [ -f "$OSRC_BENCH_JSON" ] && have jq || return 0
  local a r l t
  { jq -r '.data[]?.model_permaslug // empty | "S|" + .' "$OSRC_BENCH_JSON" 2>/dev/null
    while IFS='|' read -r a r l t; do
      # Only the short Claude and Gemini names need the lane's current id; the rest name themselves.
      case "$l:$r" in *:|*/*) ;; cc:claude-*) printf 'P|%s|%s\n' "$r" "$r" ;;
        cc:*|gm:*) printf 'P|%s|%s\n' "$r" "$(_adv_lane_id "$l" "$a" "$r")" ;;
        *) printf 'P|%s|%s\n' "$r" "$r" ;; esac
    done <<<"$1"
  } | awk -F'|' '
    function canon(s,  c){ c=tolower(s); sub(/^[^\/]*\//,"",c); sub(/-[0-9][0-9][0-9][0-9][0-9][0-9]+$/,"",c)
      gsub(/\./,"-",c); while(sub(/-(none|minimal|low|medium|high|xhigh|max)$/,"",c)){} return c }
    # claude id -> sets fam and ver (major*1000+minor); both word orders exist in the feed.
    function claude(c,  p,n,i){ fam=""; ver=0; if(c !~ /^claude-/) return 0
      n=split(c,p,"-"); for(i=2;i<=n;i++){ if(p[i] ~ /^[a-z]+$/) fam=p[i]
        else if(p[i] ~ /^[0-9][0-9]?$/) ver=(ver ? ver+p[i] : p[i]*1000) }
      return (fam!="" && ver>0) }
    $1=="S"{ c=canon($2); if(!(c in by)) by[c]=$2
      if(claude(c)){ nc++; cf[nc]=fam; cv[nc]=ver; cs[nc]=$2 } next }
    $1=="P" && !($2 in seen){ seen[$2]=1; c=canon($3)
      if(c in by){ print "R|" $2 "|" by[c]; next }
      if(claude(c)){ best=0; for(i=1;i<=nc;i++) if(cf[i]==fam && cv[i]<=ver && cv[i]>best){ best=cv[i]; s=cs[i] }
        if(best) print "R|" $2 "|" s } }'
}

# _adv_billed_rows <pool> -> V|<lane>|<resolved-or-*> for plan-lane rows that bill per use here:
# a whole lane when its login or config is per-use, a single Devin id when the cached catalog
# prices every matching variant above Free. Cache and config reads only; a lane whose billing
# cannot be read stays a plan lane, as before.
_adv_billed_rows() {
  local l raw
  for l in cc cx gm; do
    # Only per-use evidence matters here, and none of it comes from the (slow) Claude login probe.
    [ "$( _osrc_claude_plan_login() { return 1; }; osrc_lane_billing "$l" 2>/dev/null )" = metered ] && printf 'V|%s|*\n' "$l"
  done
  raw="$(_catalog_path dv 2>/dev/null)" || return 0
  raw="${raw%.json}.raw.json"
  [ -f "$raw" ] && have jq || return 0
  { jq -r '.families[]? | .family_uid as $f | .variants[]? | select((.cost_tier | type) == "string")
           | ["C", $f, .model_uid, (.cost_tier | ascii_downcase)] | join("|")' "$raw" 2>/dev/null
    printf '%s\n' "$1" | awk -F'|' '$3=="dv"{print "P|" $2}'
  } | awk -F'|' '
    function norm(s){ s=tolower(s); sub(/^[^\/]*\//,"",s); gsub(/\./,"-",s); return s }
    function add(k,free){ n[k]++; if(free) fr[k]++ }
    $1=="C"{ m=norm($3); f=norm($2); add("m" m,$4=="free"); add("f" f,$4=="free"); next }
    $1=="P" && !($2 in seen){ seen[$2]=1; k=norm($2)
      key=(("m" k) in n) ? "m" k : "f" k
      if(n[key] && !fr[key]) print "V|dv|" $2 }'
}

# _osrc_opus_list_price -> "<$/token in>|<$/token out>|<id>" for the newest Opus in the cached
# OpenRouter catalog; rc1 when no Opus price is cached.
_osrc_opus_list_price() {
  [ -f "$OSRC_MODELS_JSON" ] && have jq || return 1
  local p
  p="$(jq -r '[.data[]? | select(.id | test("^anthropic/claude-opus-[0-9]+([.-][0-9]+)?$"))
               | select((.pricing.prompt | tonumber?) > 0 and (.pricing.completion | tonumber?) > 0)
               | {id, pricing, v: (.id | sub("^anthropic/claude-opus-"; "") | gsub("-"; ".") | split(".") | map(tonumber))}]
              | sort_by(.v) | last | select(. != null) | "\(.pricing.prompt)|\(.pricing.completion)|\(.id)"' "$OSRC_MODELS_JSON" 2>/dev/null)"
  [ -n "$p" ] && printf '%s' "$p"
}

# _osrc_estimate_opus_line <input-tokens> -> the Opus comparison row of `estimate`.
_osrc_estimate_opus_line() {
  local p; p="$(_osrc_opus_list_price)" || { printf '  %-34s (no cached Opus price; refresh: %s models)\n' "OPUS (Claude)" "$0"; return 0; }
  awk -F'|' -v i="$1" '{printf "  %-34s ~$%.4f  (counterfactual: %s @ $%g/M in, $%g/M out)\n", "OPUS (Claude)", i*$1+2000*$2, $3, $1*1000000, $2*1000000}' <<<"$p"
}

# _OSRC_WARM_PICK_AWK: best row of the live-source table (results2). Vars: fn (frontier needed),
# pf (plan first), win (a resolved id to leave out: the runner-up query). Columns: 2 resolved,
# 4 tier, 8 meets, 9 demoted, 11 quality source, 12 $/task, 15 tok/s, 17 secs, 18 lane failures,
# 20 plan lane. Only rows with a live-source score compete. Plan rows go first under pf, and
# among them the lowest list-price $/task wins: the lightest draw on the plan's limits.
_OSRC_WARM_PICK_AWK='
  NF>=20 && $8=="1" && $9!="1" && $18<3 && $11!="" && $2!=win && (fn!="1" || $4=="frontier") {
    pl=(pf=="1" && $20=="1"); if($12=="" && !pl) next
    g=pl?0:1; c=($12=="")?1e9:$12+0; t=$15+0; s=$17+0
    if(!n || g<bg || (g==bg && (c<bc || (c==bc && (t>bt || (t==bt && s<bs))))))
      { n=1; bg=g; bc=c; bt=t; bs=s; keep=$0 }
  } END { if(n) print keep }'

# Per-row facts for the two programs below, fed ahead of the 9-column result rows:
# S|alias|lane|plan|no-cash|measured. "no-cash" = plan lane, or a $0 list price.
# mo=1 (scored on a substitute field): tier stand-ins are on another scale, so they compete only
# when nothing measured can (or as the frontier when no measured frontier exists).
_OSRC_FACTS_AWK='
  $1=="S" && NF==6{ k=$2"|"$3; pl[k]=$4; nc[k]=$5; ms[k]=$6; if($6=="1") anym=1; next }
  function standin(k){ return (mo=="1" && anym && ms[k]!="1") }'

# _OSRC_COHORT_AWK: the cold-cache cohort bests. Vars: eff, fn, pf, mo.
_OSRC_COHORT_AWK='
  NF>=9{ k=$1"|"$3; s=$5+0; v=$7+0; cash=(pf=="1" && nc[k]!="1")
    if(standin(k)){ if($8=="1" && $4=="frontier" && s>us){ us=s; ub=$0 } next }
    if(s>as){ as=s; av=$0 }
    if($8!="1") next
    if($4=="capable" && $9+0!=1){ w=_avw($2,eff)
      if(!cn || cash<cc || (cash==cc && (v>cv || (v==cv && w+0<cw+0)))){ cn=1; cc=cash; cv=v; cw=w; cb=$0 } }
    if($4=="frontier" && (fb=="" || cash<fc || (cash==fc && s>fs))){ fs=s; fc=cash; fb=$0 }
    if(pl[k]=="1"){ if(s>ss){ ss=s; sb=$0 } }
    else if(!pn || v>pv){ pn=1; pv=v; pb=$0 } }
  function out(tag,row,col,  F){ if(row!=""){ split(row,F,"|"); print tag"|"F[1]"|"F[2]"|"F[3]"|"F[4]"|"F[col] } }
  END{ if(cc && sb!="") cb=""   # a qualifying plan model outranks a capable one that costs cash
       if(fb=="") fb=ub
       out("ANY",av,5); out("CAP",cb,7); out("FRO",fb,5); out("SUB",sb,5); out("PAID",pb,7) }'

# _OSRC_SHORTLIST_AWK: group|primary|alias|resolved|meets.. rows in the same order as the pick.
# Vars: as above plus ra/rr/rl, the picked row, which always leads.
_OSRC_SHORTLIST_AWK='
  NF>=9{ k=$1"|"$3; cash=(pf=="1" && nc[k]!="1"); g=9; p=$5+0
    if($8=="1"){
      if(fn=="1"){ if($4=="frontier") g=cash; else if($4=="capable"){ g=2+cash; p=$7+0 } }
      else if($4=="capable" && $9+0!=1){ g=cash?2:0; p=$7+0 }
      else g=cash?3:1 }
    if(standin(k)) g+=10
    if($1==ra && $2==rr && $3==rl) g=-1
    printf "%d|%s|%s|%s|%s|%s|%s|%s|%s|%d\n", g, p, $1, $2, $3, $8, $5, $7, $9, _avw($2,eff) }'
