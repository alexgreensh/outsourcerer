#!/usr/bin/env bash
# lib/loop_meta.sh -- a loop's saved settings (task, check, model, caps), kept as JSON in
# loops/<id>/meta.json, so a value with line breaks comes back whole. Loops saved by older versions
# have a line-based `meta` file; it is still read, except where a value cannot be recovered exactly.

# _loop_meta_json <mode> <file> [args...] -> run one JSON step with jq, or python3 when jq is missing.
#   new - k v [k v ...]   print an object of string values
#   get <file> k          print the value of k, nothing when absent
#   set <file> k v        print the object with k set to v
_loop_meta_json() {
  local mode="$1" f="$2"; shift 2
  if have jq; then
    # jq on Windows writes CRLF line ends; the saved value has none.
    if [ "$mode" = get ] && [ "${OSRC_PLATFORM:-}" = windows ] && [ -z "${_LOOP_META_RAW:-}" ]; then
      _LOOP_META_RAW=1 _loop_meta_json get "$f" "$1" | tr -d '\r'; return "${PIPESTATUS[0]}"
    fi
    case "$mode" in
      new) jq -cn '[$ARGS.positional as $a | range(0; $a | length; 2) | {key: $a[.], value: $a[. + 1]}] | from_entries' --args -- "$@" ;;
      get) jq -j --arg k "$1" 'if type == "object" then (.[$k] // "") else error("not an object") end' "$f" ;;
      set) jq -c --arg k "$1" --arg v "$2" 'if type == "object" then .[$k] = $v else error("not an object") end' "$f" ;;
    esac
    return
  fi
  have python3 || { echo "loop: saving or reading loop settings needs jq or python3" >&2; return 1; }
  python3 -I -c '
import json, sys
mode, path, a = sys.argv[1], sys.argv[2], sys.argv[3:]
out = sys.stdout.buffer
if mode == "new":
    out.write((json.dumps(dict(zip(a[::2], a[1::2]))) + "\n").encode())
else:
    with open(path, encoding="utf-8") as f:
        d = json.load(f)
    if mode == "get":
        out.write(str(d.get(a[0], "")).encode("utf-8", "surrogateescape"))
    else:
        d[a[0]] = a[1]
        out.write((json.dumps(d) + "\n").encode())
' "$mode" "$f" "$@"
}

# _loop_meta_put <loop-dir> <json> -> replace meta.json in one step, private to the user.
_loop_meta_put() {
  local tmp
  [ -n "$2" ] || return 1
  tmp="$(umask 077; mktemp "$1/meta.XXXXXX" 2>/dev/null)" || return 1
  printf '%s\n' "$2" > "$tmp" 2>/dev/null && mv -f "$tmp" "$1/meta.json" 2>/dev/null || { rm -f "$tmp"; return 1; }
}

# _loop_meta_write <loop-dir> k v [k v ...]
_loop_meta_write() {
  local d="$1" doc; shift
  doc="$(_loop_meta_json new - "$@")" || return 1
  _loop_meta_put "$d" "$doc"
}

# _loop_meta_get <loop-dir> <key> -> the value ("" when absent); rc 1 when the record is unreadable.
_loop_meta_get() {
  if [ -f "$1/meta.json" ]; then _loop_meta_json get "$1/meta.json" "$2" 2>/dev/null
  else sed -n "s/^$2: //p" "$1/meta" 2>/dev/null; fi
}

# _loop_meta_whole <loop-dir> -> rc 0 when every saved value can be read back exactly. In the old line
# format a line that starts no known key, or a key seen twice, is the tail of a value with line breaks.
_loop_meta_whole() {
  if [ -f "$1/meta.json" ]; then _loop_meta_json get "$1/meta.json" task >/dev/null 2>&1; return; fi
  [ -f "$1/meta" ] || return 1
  awk '{ k = $0; if (!sub(/: .*/, "", k)) { k = $0; sub(/:$/, "", k) } }
       k !~ /^(shape|task|check|ladder|model|max|max-minutes|per-tier|verb|worktree|started|resumed)$/ { bad = 1 }
       k != "resumed" && seen[k]++ { bad = 1 }
       END { exit bad }' "$1/meta" 2>/dev/null
}

# _loop_meta_set <loop-dir> <key> <value> -> an old line-format record becomes meta.json on its first change.
_loop_meta_set() {
  local d="$1" doc k args
  if [ ! -f "$d/meta.json" ]; then
    _loop_meta_whole "$d" || return 1
    args=()
    for k in shape task check ladder model max max-minutes per-tier verb worktree started; do
      grep -q "^$k: " "$d/meta" && args+=("$k" "$(_loop_meta_get "$d" "$k")")
    done
    _loop_meta_write "$d" "${args[@]}" || return 1
  fi
  doc="$(_loop_meta_json set "$d/meta.json" "$2" "$3" 2>/dev/null)" || return 1
  _loop_meta_put "$d" "$doc"
}

# _loop_state <loop-dir> -> the loop's state, asked here by every reader (map: docs/STATE-MACHINES.md).
# `running` is only true while the process that wrote it lives; a killed loop reads `interrupted`.
_loop_state() {
  local s p
  s="$(cat "$1/state" 2>/dev/null)"
  if [ "$s" = running ]; then
    p="$(cat "$1/pid" 2>/dev/null)"
    if [ -n "$p" ]; then _osrc_job_pid_alive "$1" "$p" || s=interrupted
    # Loops from before 0.22 saved no process: a day without a write means it is gone.
    elif [ -z "$(find "$1" -mmin -1440 2>/dev/null | head -n 1)" ]; then s=interrupted; fi
  fi
  printf '%s' "${s:-?}"
}

# _loop_claim <loop-dir> -> mark the loop running under this process; rc 1 when another live one has it.
_loop_claim() {
  local d="$1" n=0 rc=1
  until _osrc_lock "$d/.claim"; do n=$((n + 1)); [ "$n" -lt 50 ] || return 1; sleep 0.1; done
  local current; current="$(_loop_state "$d")"
  if [ "$current" != running ] && [ "$current" != success ] && _loop_reap "$d" && _osrc_mutex_self_pid "$d"; then
    _loop_owner="$_OSRC_MUTEX_SELF"
    _osrc_start_utc "$_loop_owner" "$d/pid_start"
    _pid_start_identity "$_loop_owner" > "$d/pid_start" 2>/dev/null || :
    printf '%s\n' "$_loop_owner" > "$d/pid" && printf 'running\n' > "$d/state" && rc=0
  fi
  _osrc_unlock "$d/.claim"
  return "$rc"
}
