# Reserve only changes the order of eligible subscriptions. A missing name has no effect.
_osrc_reserve_store="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/budget_store.py"
_osrc_reserve_read() {
  local file="$OSRC_HOME/claude-reserve" name
  if [ -f "$file" ] && [ ! -L "$file" ] && IFS= read -r name < "$file" && _osrc_account_name_valid "$name"; then
    printf '%s\n' "$name"
  else
    printf 'off\n'
  fi
}

_osrc_reserve_write() {
  python3 -I "$_osrc_reserve_store" "$OSRC_HOME/claude-reserve" "$1" "$2" || die "accounts: cannot update reserve"
}

_osrc_account_rank() {
  # Preserve the usual ranking independently, so a missing or ineligible reserve
  # cannot change the paid fallback. Compare headroom in the tighter known window.
  awk -F '|' -v threshold="$1" -v reserve="$2" '
    function better(rank, weekly, prior, prior_weekly) {
      return rank < prior || (rank == prior && weekly != "" &&
             (prior_weekly == "" || weekly+0 < prior_weekly+0))
    }
    # A spent plan never stands in front of an account that can still take the job.
    function pick(name, rank) { print (rank >= 2 && best_rank < 2 && best != held ? best : name) }
    BEGIN { best_rank = other_rank = 99; all_low = 1 }
    {
      known = ($3 != "" || $4 != "")
      used = ($3+0 > $4+0 ? $3+0 : $4+0)
      rank = ($2 != "subscription") + 2 * (known && used >= threshold+0)
      if (better(rank, $4, best_rank, best_week)) {
        best = $1; best_week = $4; best_rank = rank
      }
      if ($2 != "subscription" || reserve == "off") next
      if ("@" $1 == "@" reserve) {
        held = $1; held_rank = rank; healthy = ($3 != "" && $4 != "" && used < 85)
      } else {
        if (!known || used < 90) all_low = 0
        if (better(rank, $4, other_rank, other_week)) {
          other = $1; other_week = $4; other_rank = rank
        }
      }
    }
    END {
      if (held != "") { if (other == "" || (healthy && all_low)) pick(held, held_rank); else pick(other, other_rank) }
      else if (best != "") print best
      else exit 1
    }'
}
