# shellcheck shell=bash
# lib/supervise_watch.sh: hand-in files for supervise (done / question / verdict).
#
#   outsourcerer.sh supervise --watch <dir|file> [...]    register, then block as usual
#   outsourcerer.sh supervise --unwatch <dir|file>         stop watching
#
# Lanes hand work in by writing files: out/L1.DONE, reviews/L1-VERDICT.md, out/L1.QUESTION. A lane
# that re-hands in REWRITES the same file, so detection that diffs file names never sees it (three
# hand-ins sat unseen 1.5-2.5 h on 2026-11-13). Every hand-in event is therefore keyed on the file's
# fingerprint, name + mtime + size + content hash: touching an empty DONE again fires, a rewrite
# with a new sha fires, an untouched file never fires twice.
#
# A watch is an ordinary owned target (id `watch.<cksum of the path>`, path in
# $OSRC_HOME/watch/<id>.path) in the owner registry, so the beacon logs its events while no
# supervise runs and the stop guard treats it as live work owed a waiter until --unwatch.
# Registering baselines the files already there (the orchestrator has seen them); re-registering
# never re-baselines, or a rewrite between two supervise runs would be swallowed.
# Each file is its own event target (its basename), so two hand-ins in one batch are two pairs.
#
# Names are lane-written input (review r4: `x';touch${IFS}PWNED;'.DONE` became a shell command in
# NEXT). A hand-in file's basename must match ^[A-Za-z0-9][A-Za-z0-9._-]*$; anything else is skipped
# with ONE notice per name. A symlink in a watched folder is skipped the same way (r5: a lane could
# point LINK.DONE at any file the orchestrator can read). A --watch path is the orchestrator's own
# input and may hold spaces (~/Library/Mobile Documents/...); only control characters are refused.
# NEXT lines quote every path with _osrc_q, so a NEXT is always one plain `cat <file>`.

# name:mtime:size:cksum of a file, or empty when it is missing.
_sv_fp() { # <path>
  [ -f "$1" ] || return 0
  local m s c
  m="$(stat -c %Y "$1" 2>/dev/null || stat -f%m "$1" 2>/dev/null)"
  read -r c s _ < <(cksum 2>/dev/null < "$1")
  printf '%s:%s:%s:%s' "$(basename "$1")" "${m:-0}" "${s:-0}" "${c:-0}"
}

# Hand-in kind of a file name: done | question | verdict | empty (not a hand-in).
# Fork-free (no tr, no subshell): it runs once per file of every watched folder on every screen read,
# and the forks cost ~7 s per live lane on a Mission Control export over a few hundred files.
# _sv_handin_kind_v sets SV_KIND; _sv_handin_kind prints it for callers that want a string.
_sv_handin_kind_v() { # <basename>
  SV_KIND=""
  case "$1" in
    *[Qq][Uu][Ee][Ss][Tt][Ii][Oo][Nn]*) SV_KIND=question ;;
    *[Vv][Ee][Rr][Dd][Ii][Cc][Tt]*) SV_KIND=verdict ;;
    *.[Dd][Oo][Nn][Ee]|*-[Dd][Oo][Nn][Ee]|[Dd][Oo][Nn][Ee]) SV_KIND=done ;;
  esac
}
_sv_handin_kind() { _sv_handin_kind_v "$1"; printf '%s' "$SV_KIND"; }

_sv_handin_name_ok() { # <basename>
  case "${1:-}" in ''|[!A-Za-z0-9]*|*[!A-Za-z0-9._-]*) return 1 ;; esac
  return 0
}
_sv_watch_path_ok() { # <absolute path>: no control characters (a newline would split the .path file)
  case "${1:-}" in /*) ;; *) return 1 ;; esac
  case "$1" in *[[:cntrl:]]*) return 1 ;; esac
  return 0
}

# One stderr notice per unusual name per watch; the name is shown with its unusual characters removed.
_sv_handin_ignored() { # <watch-id> <path> [what]
  local f k; f="$(_sv_lanes)/state/$1.ignored"; k="$(printf '%s' "$2" | cksum | awk '{print $1}')"
  grep -qx "$k" "$f" 2>/dev/null && return 0
  mkdir -p "$(_sv_lanes)/state" 2>/dev/null; printf '%s\n' "$k" >> "$f"
  if [ "${3:-}" = symlink ]; then
    printf '[outsourcerer] supervise: ignored hand-in symlink in %s: %s (a hand-in must be a regular file)\n' \
      "$(dirname "$2")" "$(basename "$2" | tr -cd 'A-Za-z0-9._-')" >&2
  else
    printf '[outsourcerer] supervise: ignored hand-in file with an unusual name in %s: %s (allowed: letters, digits, . _ -, starting with a letter or digit)\n' \
      "$(dirname "$2")" "$(basename "$2" | tr -cd 'A-Za-z0-9._-')" >&2
  fi
}

_sv_watch_id() { printf 'watch.%s' "$(printf '%s' "$1" | cksum | awk '{print $1}')"; }
_sv_watch_path() { cat "$OSRC_HOME/watch/$1.path" 2>/dev/null; }

# Files a watch covers: a watched file itself, or the hand-in files directly inside a watched dir.
# A name failing the rule is reported once (with [watch-id]) and never becomes an event.
_sv_watch_files() { # <path> [watch-id]
  local f
  if [ -f "$1" ]; then _sv_watch_one "$1" "${2:-}" any; return 0; fi
  [ -d "$1" ] || return 0
  for f in "$1"/*; do [ -f "$f" ] && _sv_watch_one "$f" "${2:-}"; done
  return 0
}
_sv_watch_one() { # <file> <watch-id> [any: a watched file needs no hand-in name]
  local b="${1##*/}"
  [ -n "${3:-}" ] || { _sv_handin_kind_v "$b"; [ -n "$SV_KIND" ]; } || return 0
  if [ -z "${3:-}" ] && [ -L "$1" ]; then [ -z "$2" ] || _sv_handin_ignored "$2" "$1" symlink; return 0; fi
  if _sv_handin_name_ok "$b"; then printf '%s\n' "$1"
  elif [ -n "$2" ]; then _sv_handin_ignored "$2" "$1"; fi
  return 0
}

_sv_wstate() { printf '%s/state/%s.%s' "$(_sv_lanes)" "$1" "$(basename "$2" | tr -cd 'A-Za-z0-9._-')"; }

# Register <path> (absolute), baseline it once; prints the watch id.
_sv_watch_add() { # <path>
  local p id f d
  p="$(cd "$(dirname "$1")" 2>/dev/null && printf '%s/%s' "$(pwd -P)" "$(basename "$1")")" || return 1
  [ -e "$p" ] || return 1
  _sv_watch_path_ok "$p" || return 2
  id="$(_sv_watch_id "$p")"
  mkdir -p "$OSRC_HOME/watch" "$(_sv_lanes)/state" 2>/dev/null || return 1
  if [ ! -f "$OSRC_HOME/watch/$id.path" ]; then
    printf '%s\n' "$p" > "$OSRC_HOME/watch/$id.path"
    # One batch, no fork per file: under load a per-file $(_sv_wstate) came back empty for ~1 in 4 of
    # 400 files, the baseline was lost and each such file fired as a new hand-in (test_supervise_lock.sh).
    local -a fl=(); local i=0 sd; sd="$(_sv_lanes)/state"
    while IFS= read -r f; do [ -n "$f" ] && fl[${#fl[@]}]="$f"; done < <(_sv_watch_files "$p")
    if [ "${#fl[@]}" -gt 0 ]; then
      _sv_fp_batch "${fl[@]}"
      for f in "${fl[@]}"; do printf '%s\n' "${_SV_FPS[$i]}" > "$sd/$id.${f##*/}"; i=$((i + 1)); done
    fi
  fi
  printf '%s' "$id"
}

_sv_watch_rm() { # <path> [sid]
  local p id
  p="$(cd "$(dirname "$1")" 2>/dev/null && printf '%s/%s' "$(pwd -P)" "$(basename "$1")")" || p="$1"
  id="$(_sv_watch_id "$p")"
  rm -f "$OSRC_HOME/watch/$id.path" "$(_sv_lanes)/state/$id".* 2>/dev/null
  [ -n "${2:-}" ] && rm -f "$OSRC_HOME/owners/$2/$id" "$OSRC_HOME/supervise/$2/$id.since" 2>/dev/null
  printf '%s' "$id"
}

# Fingerprints of many files with two forks in all (stat + cksum over the whole list), not ~6 per
# file: an unchanged pass over a watched folder runs under supervise's per-target lock, and at ~42 ms
# a file about 600 hand-ins went past its 120 s stale limit (torture H16). Sets _SV_FPS[i] to exactly
# what _sv_fp prints for $i; any file the batch cannot line up (vanished mid-scan) falls back to _sv_fp.
_sv_fp_batch() { # <file>...
  local n=$# i=0 f m c s rest
  local -a ms=() ck=()
  _SV_FPS=()
  [ "$n" -gt 0 ] || return 0
  while IFS= read -r m; do ms[${#ms[@]}]="$m"; done < <(stat -c %Y "$@" 2>/dev/null || stat -f%m "$@" 2>/dev/null)
  while IFS= read -r c; do ck[${#ck[@]}]="$c"; done < <(cksum "$@" 2>/dev/null)
  for f in "$@"; do
    if [ "${#ms[@]}" = "$n" ] && [ "${#ck[@]}" = "$n" ]; then
      read -r c s rest <<<"${ck[$i]}"
      if [ "$rest" = "$f" ] && [ -f "$f" ]; then
        m="${ms[$i]}"; _SV_FPS[$i]="${f##*/}:${m:-0}:${s:-0}:${c:-0}"; i=$((i + 1)); continue
      fi
    fi
    _SV_FPS[$i]="$(_sv_fp "$f")"; i=$((i + 1))
  done
}

# Observe one watch: log an event per hand-in file whose fingerprint changed. Sets SV_OUT=1 (a
# watch is owed a waiter) and SV_WT (the file targets, for supervise's replay filter).
# Runs under the target lock, so changed files are handled for at most a quarter of its stale limit
# (OSRC_SUPERVISE_LOCK_STALE) per pass; the rest keep their old fingerprint and fire on the next pass.
_sv_observe_watch() { # <id> <src> <owner>
  local id="$1" p f b fp st old kind k d nx rep sd i=0 t0=$SECONDS budget
  local -a fl=()
  SV_OUT=1; SV_WT=""
  p="$(_sv_watch_path "$id")"
  [ -n "$p" ] || { SV_DROP=1; return 0; }   # unwatched: the owner record goes
  budget=$(( $(_sv_num "${OSRC_SUPERVISE_LOCK_STALE:-}" 120) / 4 )); [ "$budget" -ge 1 ] || budget=1
  sd="$(_sv_lanes)/state"
  while IFS= read -r f; do [ -n "$f" ] && fl[${#fl[@]}]="$f"; done < <(_sv_watch_files "$p" "$id")
  [ "${#fl[@]}" -gt 0 ] || return 0
  _sv_fp_batch "${fl[@]}"
  for f in "${fl[@]}"; do
    fp="${_SV_FPS[$i]}"; i=$((i + 1))
    b="${f##*/}"   # _sv_watch_files only lists names matching ^[A-Za-z0-9][A-Za-z0-9._-]*$ (= _sv_wstate's)
    SV_WT="$SV_WT $b"
    st="$sd/$id.$b"; old=""
    [ -f "$st" ] && { IFS= read -r old < "$st" || true; }
    [ "$fp" = "$old" ] && continue
    [ $(( SECONDS - t0 )) -lt "$budget" ] || continue   # over budget: next pass
    _sv_handin_kind_v "$b"; kind="$SV_KIND"
    case "$kind" in
      question) k=question; d="hand-in question $b"; nx="cat $(_osrc_q "$f")" ;;
      verdict) k=done; d="review verdict $b"; nx="cat $(_osrc_q "$f")" ;;
      *) k=done; d="hand-in $b"; rep="${f%/*}/$(printf '%s' "$b" | sed -E 's/\.?DONE$//')-REPORT.md"
         if [ -f "$rep" ]; then nx="cat $(_osrc_q "$rep")"; else nx="cat $(_osrc_q "$f")"; fi
         # lib/proof.sh: a hand-in without proof for the lane's head goes back to the lane instead.
         if type osrc_proof_handin >/dev/null 2>&1 && ! osrc_proof_handin "$(printf '%s' "$b" | sed -E 's/[.-]?DONE$//')" "$fp"; then
           _sv_append "$_PR_EV_KIND" "$b" "$_PR_EV_DETAIL" "$_PR_EV_NEXT" "$2" "$3" && printf '%s\n' "$fp" > "$st"
           continue
         fi ;;
    esac
    [ -s "$st" ] && d="$d rewritten (re-hand-in)" || d="$d written"
    d="$d; fp ${fp#*:}"
    _sv_append "$k" "$b" "$d" "$nx" "$2" "$3" "handin/$id/$fp" && printf '%s\n' "$fp" > "$st"
  done
  return 0
}

# A lane's done contract fingerprint (L6: $OSRC_HOME/done/<id>.json), so a re-hand-in is a new
# `done` even when the screen did not change: file: -> the file's fingerprint, branch: -> the tip
# sha. No contract: the watched hand-in file's fingerprint. Empty for check:/pr: or neither (the
# screen hash keys the event then).
_sv_done_fp() { # <id>
  local j spec cwd p
  j="$OSRC_HOME/done/$1.json"
  if [ ! -f "$j" ]; then
    if p="$(_sv_handin_file "$1")"; then _sv_fp "$p"; elif type _sv_local_ready_fp >/dev/null 2>&1; then _sv_local_ready_fp "$1"; fi
    return 0
  fi
  spec="$(jq -r '.spec // ""' "$j" 2>/dev/null)"; cwd="$(jq -r '.cwd // ""' "$j" 2>/dev/null)"
  case "$spec" in
    file:*) p="${spec#file:}"; case "$p" in /*) ;; *) p="${cwd:-.}/$p" ;; esac; _sv_fp "$p" ;;
    branch:*) p="${spec#branch:}"; git -C "${cwd:-.}" rev-parse -q --verify "${p%@*}^{commit}" 2>/dev/null ;;
  esac
}
