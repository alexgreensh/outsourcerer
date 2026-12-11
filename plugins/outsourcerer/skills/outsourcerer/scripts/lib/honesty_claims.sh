# shellcheck shell=bash
# lib/honesty_claims.sh -- H11 claim vs run at the hand-in (lib/proof.sh osrc_proof_handin). The brief and the
# mid-run guard pass live in lib/honesty_life.sh.
# osrc_proof_claims <lane>: what the lane's RESULT/READY/DONE lines and RESULT/READY commit-body lines claim
#   (rc=0, N passed 0 failed, sha=) against its proof.json. One line per contradiction; empty when none or
#   when it can't tell (no proof, proof for another head).
osrc_proof_claims() { # <lane>
  local f d b
  f="$OSRC_HOME/proof/$1/proof.json"; [ -f "$f" ] || return 0
  d="$(jq -r '.dir // ""' "$f" 2>/dev/null)"; b="$(jq -r '.base_sha // ""' "$f" 2>/dev/null)"
  [ -n "$d" ] && [ -d "$d" ] && [ -n "$b" ] || return 0
  python3 -I "$_OSRC_GUARDS_LIBDIR/honesty_lib/claims.py" "$d" "$b" "$f" 2>/dev/null | sed -n 's/^WHAT: //p'
}
