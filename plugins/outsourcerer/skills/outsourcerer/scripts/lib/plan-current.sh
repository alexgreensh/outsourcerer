# plan-current.sh -- which plan a plain `task ...` / `plan run` command means (bash 3.2 safe).
#
# State under $OSRC_HOME/plans:
#   current                 the machine-wide current plan (line 1) and, when an orchestrator set
#                           it, "owner=<session id>" on line 2
#   .current.d/<owner>      one orchestrator session's own current plan
#
# The owner is OSRC_PLAN_OWNER, else CLAUDE_CODE_SESSION_ID (the id lib/owner_scope.sh uses).
# A caller with an owner reads its own file first, so another session's `plan new` never moves
# its plain `task ...` commands. `plan new` moves the machine-wide plan only when nobody else set
# it; otherwise it keeps it, says so, and still makes the new plan current for its own owner.

_plan_owner_id() {
  local o="${OSRC_PLAN_OWNER:-${CLAUDE_CODE_SESSION_ID:-}}"
  case "$o" in ''|.*|*[!A-Za-z0-9._-]*) return 1 ;; esac
  [ "${#o}" -le 128 ] || return 1
  printf '%s' "$o"
}

_plan_owner_file() { printf '%s/.current.d/%s' "$(_plans_root)" "$1"; }

# _plan_current_line <file> -> the plan name on line 1 when it is a valid name.
_plan_current_line() {
  local c=""
  [ -f "$1" ] && c="$(head -n 1 "$1" 2>/dev/null | tr -d '\r\n')"
  _plan_name_ok "$c" || return 1
  printf '%s' "$c"
}

# _plan_current_holder -> the owner recorded on the machine-wide current plan (empty when none).
_plan_current_holder() {
  [ -f "$(_plans_root)/current" ] || return 0
  sed -n '2s/^owner=//p' "$(_plans_root)/current" 2>/dev/null | tr -d '\r\n'
}

# _plan_current -> this caller's current plan: its own when it has one that still exists, else the
# machine-wide one.
_plan_current() {
  local o c
  if o="$(_plan_owner_id)" && c="$(_plan_current_line "$(_plan_owner_file "$o")")" \
     && [ -f "$(_plan_dir "$c")/plan.json" ]; then
    printf '%s' "$c"; return 0
  fi
  _plan_current_line "$(_plans_root)/current"
}

# _plan_set_current <name> <new|use> -> rc 1 when nothing could be saved. The machine-wide plan is
# kept when it is a live plan that someone else set: always for a caller with an owner (it gets
# its own pointer instead), and on `plan new` for a caller without one (a typed `plan use` still
# switches it). Prints one line saying which plan stayed current.
_plan_set_current() {
  local name="$1" why="${2:-use}" o="" holder cur
  o="$(_plan_owner_id)" || o=""
  if [ -n "$o" ]; then
    _mkdir_private "$(_plans_root)/.current.d" || return 1
    printf '%s\n' "$name" | _factory_write_file "$(_plan_owner_file "$o")" || return 1
  fi
  holder="$(_plan_current_holder)"
  cur="$(_plan_current_line "$(_plans_root)/current" 2>/dev/null)" || cur=""
  if [ -n "$cur" ] && [ "$cur" != "$name" ] && [ "$holder" != "$o" ] && [ -f "$(_plan_dir "$cur")/plan.json" ] \
     && { [ -n "$o" ] || [ "$why" = new ]; }; then
    if [ -n "$o" ]; then echo "plan '$cur' stays the machine-wide current plan (set elsewhere); '$name' is current for this session only."
    else echo "plan '$cur' stays the current plan (another session set it), so '$name' was not made current. Pass --plan $name, or switch with: outsourcerer plan use $name"; fi
    return 0
  fi
  if [ -n "$o" ]; then printf '%s\nowner=%s\n' "$name" "$o"; else printf '%s\n' "$name"; fi \
    | _factory_write_file "$(_plans_root)/current"
}

# _plan_current_forget <name> -> drop every current-plan pointer that names a removed plan.
_plan_current_forget() {
  local f
  [ "$(_plan_current_line "$(_plans_root)/current" 2>/dev/null)" = "$1" ] && rm -f "$(_plans_root)/current"
  for f in "$(_plans_root)/.current.d"/*; do
    [ -f "$f" ] || continue
    [ "$(_plan_current_line "$f" 2>/dev/null)" = "$1" ] && rm -f "$f"
  done
  return 0
}
