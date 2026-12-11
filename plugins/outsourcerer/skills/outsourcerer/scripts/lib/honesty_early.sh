# shellcheck shell=bash
# lib/honesty_early.sh -- the honesty guard before READY: at a lane's first commit, and on the hand-in's claims.
#
# osrc_honesty_early_scan [src]   called from supervise's observe pass (every beacon/supervise tick). For each
#   lane with a pinned base (proof/<lane>/base.json: dir, sha) whose checkout has committed past that base,
#   run lib/guards/honesty.py ONCE on the lane's diff and record proof/<lane>/early-honesty.json
#   {lane, head, ts, findings}. Any finding is logged as a `honesty` event in lanes/events.jsonl, so the
#   orchestrator sees a cheat while the lane is still working, not only at READY. Observe only: it never
#   blocks, messages the lane, or changes its proof rounds; `proof run` runs the guard again at READY.
# osrc_proof_claims <lane>        H11 claim vs run for the READY gate: what the lane's RESULT/READY/report
#   lines and commit bodies claim (rc=0, N passed 0 failed, sha=) against its proof.json. Prints one line
#   per contradiction; empty when none or when it can't tell.

_osrc_honesty_early_one() { # <lane> <dir> <base-sha> -> FINDING json lines
  local lane="$1" dir="$2" base="$3" t
  t="$(mktemp -d "${TMPDIR:-/tmp}/osrc-hon-early.XXXXXX")" || return 1
  git -C "$dir" show "$base:.outsourcerer/guards.conf" > "$t/guards.conf" 2>/dev/null || rm -f "$t/guards.conf"
  ( cd "$dir" && _osrc_guards_diff "$base" "$t" \
      && OSRC_GUARD_DIFF="$t/diff" OSRC_GUARD_FILES="$t/files" OSRC_GUARD_BASE="$base" OSRC_GUARD_BASE_REF="$base" \
         OSRC_GUARD_CFGDIR="$t" OSRC_GUARD_TMP="$t" OSRC_GUARD_MODE=observe OSRC_GUARD_MODE_FORCED=0 OSRC_GUARD_LANE="$lane" \
         python3 -I "$_OSRC_GUARDS_LIBDIR/honesty.py" ) 2>/dev/null | sed -n 's/^FINDING: //p'
  rm -rf "$t"
}

osrc_honesty_early_scan() { # [src]
  local src="${1:-beacon}" f pd lane dir sha head found n ids
  type _osrc_guards_diff >/dev/null 2>&1 && [ -f "$_OSRC_GUARDS_LIBDIR/honesty.py" ] || return 0
  for f in "$OSRC_HOME"/proof/*/base.json; do
    [ -f "$f" ] || continue
    pd="${f%/base.json}"; lane="${pd##*/}"
    [ ! -f "$pd/early-honesty.json" ] || continue
    dir="$(jq -r '.dir // ""' "$f" 2>/dev/null)"; sha="$(jq -r '.sha // ""' "$f" 2>/dev/null)"
    [ -n "$dir" ] && [ -d "$dir" ] && [ -n "$sha" ] || continue
    head="$(git -C "$dir" rev-parse -q --verify HEAD 2>/dev/null)" || continue
    [ "$head" != "$sha" ] && git -C "$dir" merge-base --is-ancestor "$sha" "$head" 2>/dev/null || continue
    found="$(_osrc_honesty_early_one "$lane" "$dir" "$sha" | jq -cs '.' 2>/dev/null)" || found='[]'
    [ -n "$found" ] || found='[]'
    jq -cn --arg l "$lane" --arg h "$head" --argjson ts "$(date +%s)" --argjson f "$found" '{lane:$l, head:$h, ts:$ts, findings:$f}' \
      > "$pd/early-honesty.json.tmp.$$" 2>/dev/null && mv -f "$pd/early-honesty.json.tmp.$$" "$pd/early-honesty.json"
    n="$(jq 'length' <<<"$found")"
    [ "${n:-0}" -gt 0 ] 2>/dev/null || continue
    ids="$(jq -r '[.[] | .id + " " + .file + ":" + (.line|tostring)] | unique | .[:4] | join(", ")' <<<"$found")"
    type _sv_append >/dev/null 2>&1 && _sv_append honesty "$lane" \
      "$n honesty finding(s) at the lane's first commit ${head:0:7}: $ids (observe; READY proof runs the guard again)" \
      "cd $(printf '%q' "$dir") && ${SCRIPT_PATH:-outsourcerer} guards run --base $sha --lane $lane" "$src"
  done
  return 0
}

osrc_proof_claims() { # <lane>
  local f d b
  f="$OSRC_HOME/proof/$1/proof.json"; [ -f "$f" ] || return 0
  d="$(jq -r '.dir // ""' "$f" 2>/dev/null)"; b="$(jq -r '.base_sha // ""' "$f" 2>/dev/null)"
  [ -n "$d" ] && [ -d "$d" ] && [ -n "$b" ] || return 0
  python3 -I "$_OSRC_GUARDS_LIBDIR/honesty_lib/claims.py" "$d" "$b" "$f" 2>/dev/null | sed -n 's/^WHAT: //p'
}
