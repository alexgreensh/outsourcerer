# Only numbers, public labels and size sources come back from the planner.
_osrc_load_py() { python3 -I "$_OSRC_FACTORY_DIR/lib/load_plan.py" "$@"; }

_osrc_load_idle() { _osrc_load_py idle "$1" 2>/dev/null || printf '?'; }

_osrc_has_machines() {
  local f
  for f in "$OSRC_HOME"/machines/hosts/*; do [ ! -f "$f" ] || return 0; done
  return 1
}

_osrc_load_room() {
  local action=room d="$OSRC_HOME/heavy-admission" me=0 owner=room project=room spec=""
  local max_cpu=1 max_mb=0 sampled sample pressure disk floor rest
  [ ! -L "$d" ] || return 1
  _osrc_admit_capacity
  _osrc_load_readings || return 1
  read -r disk floor rest <<< "$(_osrc_disk_readings)"
  sample="$sample disk_kb=$disk floor_kb=$floor"
  _osrc_admit_step
}

_osrc_load_readings() {
  sampled="$(date +%s)" || return 1
  sample="$(osrc_mac_load)" || sample="available_mb=?"
  case " $sample " in *" idle_cores="*) ;; *) sample="$sample idle_cores=$(_osrc_load_idle "$max_cpu")" ;; esac
  pressure="$(_osrc_admit_pressure "$sample" 0)"
}

_osrc_load_decide() {
  local mode=--list _OSRC_SLOTS_N=0
  case "$action" in where|compare|room) mode=--preview ;; esac
  _osrc_slots_count "$mode" "$d"/running.* "$d"/waiting.* |
    _osrc_load_py plan "$d" "$action" "$me" "$owner" "$project" "$max_cpu" "$max_mb" \
      "$sample" "$sampled" "$pressure" "$quiet" "$spec"
}

_osrc_load_exec() {
  case "$workers" in
    0) ;;
    1) echo "heavy: run with 1 worker" >&2 ;;
    *) echo "heavy: run with $workers workers" >&2 ;;
  esac
  exec python3 -I "$_OSRC_FACTORY_DIR/lib/load_plan.py" exec "$d" "$spec" "$workers" "$@"
}
