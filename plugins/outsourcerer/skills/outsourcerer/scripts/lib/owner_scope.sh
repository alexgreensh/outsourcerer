# Only positive ownership counts. Adoption moves these files between sessions.
_osrc_guard_targets() {
  local sid f id
  sid="$(_owner_sid)"
  [ -n "$sid" ] || return 0
  for f in "$OSRC_HOME/owners/$sid"/*; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    id="${f##*/}"
    case "$id" in *$'\n'*) continue ;; esac
    printf '%s\n' "$id"
  done
}
