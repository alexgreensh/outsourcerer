#!/usr/bin/env bash
# lib/hub-phone.sh -- Mission Control on the phone, server half (references/hub.md "On the phone").
# One permanent private claude.ai artifact per user. Its URL lives in ONE file,
# $OSRC_HOME/hub/artifact-url; every orchestrator in every session reads it and writes to that
# artifact only. `hub link <url>` pins it once (a different URL is refused while one is pinned).
# The supervise tick calls _osrc_phone_sync_tick: when the export changed and the last sync is older
# than OSRC_MC_SYNC_MIN (5) minutes, it writes a capped payload (changed docs only) and appends ONE
# `mc-sync` wake event for the session whose tick won the per-user lock. The orchestrator then
# publishes the payload with if_version writes (the page and the data tool live on its side), then
# acks with `hub link synced <id>`; only the ack moves the baseline (base.pending.json -> acked.json).
# Versions before 0.20 move their base.json without an ack, so that file is never read here.
# Sourced by outsourcerer.sh's lib loader; bash 3.2 safe.

_osrc_phone_dir() { printf '%s/hub/mc-sync' "$OSRC_HOME"; }
_osrc_phone_url_file() { printf '%s/hub/artifact-url' "$OSRC_HOME"; }
_osrc_phone_url_ok() { # <url>: a claude.ai artifact link, nothing else
  [ "${#1}" -le 200 ] && printf '%s' "$1" | grep -Eq '^https://claude\.ai/(code/)?artifact/[A-Za-z0-9_-]{6,}$'
}
_osrc_phone_num() { case "$1" in ''|*[!0-9]*) printf '%s' "$2" ;; *) printf '%s' "$1" ;; esac; }

# _osrc_phone_url -> the pinned URL on stdout, or nothing (status 1). Anything malformed reads as unpinned.
_osrc_phone_url() {
  local f u; f="$(_osrc_phone_url_file)"
  [ -f "$f" ] && [ ! -L "$f" ] || return 1
  u="$(head -c 400 "$f" 2>/dev/null | head -1 | tr -d '\r ')"
  _osrc_phone_url_ok "$u" || return 1
  printf '%s\n' "$u"
}
# Off is its own marker, so switching sync off never loses the one pinned URL.
_osrc_phone_off() { [ "${OSRC_MC_SYNC:-1}" = 0 ] || [ -f "$(_osrc_phone_dir)/off" ]; }

# _osrc_phone_say: the one-line phone link, when one is pinned (hub report, mc).
_osrc_phone_say() { local u; u="$(_osrc_phone_url)" || return 0; printf 'Mission Control on your phone: %s\n' "$u"; }

# The per-user lock is a directory born with an `owner` file ("<pid> <token>"): it is built under a
# unique name and renamed into place, so no contender ever sees a fresh lock without its owner.
# Takeover only of a stale lock: owner pid dead, or no owner and older than 2 min, or older than
# OSRC_MC_LOCK_MAX_MIN (30; a recycled pid). One contender at a time may take over (lock.break), and it
# reads the owner again first, so a newer holder's lock is never touched, not even for a moment.
# Unlock removes the lock only while it holds our token.
_osrc_phone_mv() { # <src> <dst>: one rename(2), refused when <dst> exists (never moves INTO a dir)
  { [ -e "$2" ] || [ -L "$2" ]; } && return 1
  if command -v perl >/dev/null 2>&1; then
    perl -e 'exit 1 if -e $ARGV[1] || -l $ARGV[1]; rename($ARGV[0], $ARGV[1]) or exit 1' "$1" "$2" 2>/dev/null; return $?
  fi
  if command -v python3 >/dev/null 2>&1; then
    python3 -I -c 'import os,sys
if os.path.lexists(sys.argv[2]): sys.exit(1)
os.rename(sys.argv[1], sys.argv[2])' "$1" "$2" 2>/dev/null; return $?
  fi
  mv "$1" "$2" 2>/dev/null
}
_osrc_phone_owner() { [ -f "$1/owner" ] && [ ! -L "$1/owner" ] && head -c 200 "$1/owner" 2>/dev/null | head -1; }
_osrc_phone_stale() { # <lock dir> <owner line or empty>
  local pid maxm; maxm="$(_osrc_phone_num "${OSRC_MC_LOCK_MAX_MIN:-}" 30)"
  [ -n "$(find "$1" -maxdepth 0 -mmin +"$maxm" 2>/dev/null)" ] && return 0
  if [ -n "$2" ]; then
    pid="$(_osrc_phone_num "${2%% *}" '')"; [ -n "$pid" ] || return 0
    kill -0 "$pid" 2>/dev/null && return 1; return 0
  fi
  [ -n "$(find "$1" -maxdepth 0 -mmin +2 2>/dev/null)" ]
}
_osrc_phone_takeover() { # <token judged stale, or - for no owner>: 0 when that stale lock is gone
  local lk b x got rc=1; lk="$(_osrc_phone_dir)/lock"; b="$lk.break"
  if ! _osrc_atomic_mkdir "$b"; then   # a takeover needs far less than a minute: an older one was killed
    [ -z "$(find "$b" -maxdepth 0 -mmin +1 2>/dev/null)" ] || rmdir "$b" 2>/dev/null; return 1
  fi
  got="$(_osrc_phone_owner "$lk")"; got="${got#* }"; [ -n "$got" ] || got=-
  if [ "$got" = "$1" ]; then
    x="$lk.stale.$RANDOM$RANDOM"; _osrc_phone_mv "$lk" "$x" && rm -rf "$x" && rc=0
  fi
  rmdir "$b" 2>/dev/null; return "$rc"
}
_osrc_phone_lock() { # take the per-user lock; sets _OSRC_PHONE_TOKEN
  local d lk me tok tok_old t own; d="$(_osrc_phone_dir)"; lk="$d/lock"
  me="$(exec sh -c 'echo $PPID')"; tok="$me.$RANDOM$RANDOM.$(date +%s)"; t="$d/lock.new.$tok"
  ( umask 077; _osrc_atomic_mkdir "$t" && printf '%s %s\n' "$me" "$tok" > "$t/owner" ) 2>/dev/null || { rm -rf "$t"; return 1; }
  if ! _osrc_phone_mv "$t" "$lk" && ! { [ ! -e "$lk" ] && _osrc_phone_mv "$t" "$lk"; }; then   # once more if it just went
    own="$(_osrc_phone_owner "$lk")"; tok_old="${own#* }"; [ -n "$own" ] || tok_old=-
    _osrc_phone_stale "$lk" "$own" && _osrc_phone_takeover "$tok_old" && _osrc_phone_mv "$t" "$lk" || { rm -rf "$t"; return 1; }
  fi
  _OSRC_PHONE_TOKEN="$tok"
}
_osrc_phone_unlock() {
  local d lk x got; d="$(_osrc_phone_dir)"; lk="$d/lock"
  [ -n "${_OSRC_PHONE_TOKEN:-}" ] || return 0
  got="$(_osrc_phone_owner "$lk")"
  if [ "${got#* }" = "$_OSRC_PHONE_TOKEN" ]; then
    x="$d/lock.rel.$_OSRC_PHONE_TOKEN"
    if _osrc_phone_mv "$lk" "$x"; then
      got="$(_osrc_phone_owner "$x")"
      if [ "${got#* }" = "$_OSRC_PHONE_TOKEN" ]; then rm -rf "$x"; else _osrc_phone_mv "$x" "$lk" || rm -rf "$x"; fi
    fi
  fi
  _OSRC_PHONE_TOKEN=
}
_osrc_phone_prep() { # make the hub/mc-sync folder, refusing symlinks on the way
  local h="$OSRC_HOME/hub" d; d="$(_osrc_phone_dir)"
  [ ! -L "$h" ] && [ ! -L "$d" ] || { echo "hub link: $d or its parent is a symlink, refusing" >&2; return 1; }
  mkdir -p "$d" 2>/dev/null && chmod 700 "$d" 2>/dev/null; [ -d "$d" ]
}

# cmd_hub_link [<url> | off | on | synced [<id>] | --clear | --force <url>]: print, pin, ack a published
# payload, or switch phone sync off/on.
cmd_hub_link() {
  local force=0 u cur f tmp; f="$(_osrc_phone_url_file)"
  [ "${1:-}" = --force ] && { force=1; shift; }
  u="${1:-}"
  if [ -z "$u" ]; then
    _osrc_phone_off && echo "Mission Control phone sync is off (hub link on turns it back on)." >&2
    if cur="$(_osrc_phone_url)"; then printf '%s\n' "$cur"; return 0; fi
    _osrc_phone_off && return 0
    echo "No phone artifact pinned yet. Publish Mission Control as an artifact, then: hub link <url>" >&2; return 1
  fi
  _osrc_phone_prep || return 1
  [ ! -L "$f" ] || { echo "hub link: $f is a symlink, refusing" >&2; return 1; }
  case "$u" in
    --clear) _osrc_phone_lock || { echo "hub link: another session holds the lock, try again" >&2; return 1; }
             rm -f "$f" "$(_osrc_phone_dir)"/base*.json "$(_osrc_phone_dir)"/{acked,payload}.json; _osrc_phone_unlock; echo "Phone artifact unpinned."; return 0 ;;
    synced) _osrc_phone_ack "${2:-}"; return $? ;;
    off|on) [ "$u" = off ] && : > "$(_osrc_phone_dir)/off" || rm -f "$(_osrc_phone_dir)/off"
            echo "Mission Control phone sync is $u."; return 0 ;;
    *) _osrc_phone_url_ok "$u" || { echo "hub link: '$u' is not a claude.ai artifact link (https://claude.ai/artifact/<id>)" >&2; return 1; } ;;
  esac
  _osrc_phone_lock || { echo "hub link: another session holds the lock, try again" >&2; return 1; }
  cur="$(_osrc_phone_url)"
  if [ -n "$cur" ] && [ "$cur" != "$u" ] && [ "$force" = 0 ]; then
    _osrc_phone_unlock
    printf 'hub link: Mission Control already lives at %s; every session writes there. Use that one (or: hub link --force <url>).\n' "$cur" >&2
    return 1
  fi
  if [ "$cur" = "$u" ]; then _osrc_phone_unlock; printf 'Already pinned: %s\n' "$u"; return 0; fi
  tmp="$f.tmp.$$"; ( umask 077; printf '%s\n' "$u" > "$tmp" ) && mv -f "$tmp" "$f" || { rm -f "$tmp"; _osrc_phone_unlock; echo "hub link: could not write $f" >&2; return 1; }
  rm -f "$(_osrc_phone_dir)"/base*.json "$(_osrc_phone_dir)"/{acked,payload}.json "$(_osrc_phone_dir)/off"   # a new artifact starts empty: the next sync sends every doc
  _osrc_phone_unlock
  printf 'Pinned. %s\n' "$(_osrc_phone_say)"
}

# _osrc_phone_ack [<sync id>] (hub link synced): the orchestrator published payload.json, so its
# baseline (base.pending.json) becomes THE baseline. Until then every tick diffs against the last
# acked one, so nothing an unpublished payload carried is lost. An id that is not the pending one
# (a newer payload superseded it) is refused: publish the newer payload and ack that.
_osrc_phone_ack() {
  local d pend cur; d="$(_osrc_phone_dir)"; pend="$d/base.pending.json"
  case "$1" in *[!0-9]*) echo "hub link synced: '$1' is not a sync id (the number in the mc-sync NEXT)" >&2; return 1 ;; esac
  _osrc_phone_lock || { echo "hub link: another session holds the lock, try again" >&2; return 1; }
  if [ ! -f "$pend" ] || [ -L "$pend" ]; then _osrc_phone_unlock; echo "Nothing to confirm: no unpublished phone payload."; return 0; fi
  cur="$(jq -r '.id // empty' "$pend" 2>/dev/null)"
  [ -n "$cur" ] || { _osrc_phone_unlock; echo "hub link synced: $pend is unreadable, so nothing was confirmed; the next mc-sync event sends everything again" >&2; return 1; }
  if [ -n "$1" ] && [ "$1" != "$cur" ]; then
    _osrc_phone_unlock
    printf 'hub link synced: payload %s was superseded by %s; publish %s, then hub link synced %s\n' "$1" "${cur:-?}" "$d/payload.json" "${cur:-}" >&2
    return 1
  fi
  if [ "$(jq -r '.sync // empty' "$d/payload.json" 2>/dev/null)" != "$cur" ]; then   # a session on an older version wrote over it
    _osrc_phone_unlock; echo "hub link synced: $d/payload.json is no longer payload ${cur:-?}; the next mc-sync event sends it again" >&2; return 1
  fi
  jq -c '{id, p, l}' "$pend" > "$d/acked.json.tmp.$$" && mv -f "$d/acked.json.tmp.$$" "$d/acked.json" && rm -f "$pend" "$d/payload.json" \
    || { rm -f "$d/acked.json.tmp.$$"; _osrc_phone_unlock; echo "hub link synced: could not write $d/acked.json" >&2; return 1; }
  _osrc_phone_unlock
  echo "Phone sync confirmed (payload ${cur:-?}); the next payload diffs from here."
}

# _osrc_phone_payload <export.json> <acked.json|-> <out> <full 0|1> [<base.pending.json>]: the capped sync payload.
# Whatever an unacked payload carried is sent again (its `t` ids, `tl` for limits), changed back or not:
# it may have been published without the ack, and then the phone shows it. Both files go in by name; as an
# argument a baseline over 128 KB (Linux) or 1 MB (macOS) would stop jq from starting.
# Change detection ignores clocks (keys ending At/_at, ages, "updated" stamps), so a tick that only
# moved time sends nothing. Caps: OSRC_MC_SYNC_MAX_DOCS (40) projects, OSRC_MC_SYNC_DOC_MAX (48000)
# bytes per doc (history then lanes then board trimmed, then a stub), limits only when they changed.
# Shipped projects older than the export's 7 days are already gone from it, so they land in `removed`.
_osrc_phone_payload() {
  local maxd maxb base=/dev/null pend=/dev/null
  maxd="$(_osrc_phone_num "${OSRC_MC_SYNC_MAX_DOCS:-}" 40)"; maxb="$(_osrc_phone_num "${OSRC_MC_SYNC_DOC_MAX:-}" 48000)"
  [ "$4" = 0 ] && [ -f "$2" ] && base="$2"
  [ -n "${5:-}" ] && [ -f "$5" ] && pend="$5"
  jq -c --slurpfile bf "$base" --slurpfile pf "$pend" --argjson maxd "$maxd" --argjson maxb "$maxb" --arg full "$4" '
    def calm: walk(if type == "object" then with_entries(select(.key | test("(At|_at|_s|Min|MinAgo|^updated|^age|^exported|^generated|^checked)$|^(updated|age|idle)") | not)) else . end);
    def h: calm | tojson;
    def fit: if (tojson | length) <= $maxb then . else
        (. + {truncated:true} | del(.history)) as $a | if ($a | tojson | length) <= $maxb then $a else
        ($a + {lanes: ((.lanes // [])[:20])}) as $b | if ($b | tojson | length) <= $maxb then $b else
        ($b | del(.boardTracks, .flow, .themes, .members)) as $c | if ($c | tojson | length) <= $maxb then $c else
        {id, name, status, pct, next, summary: ((.summary // "") | tostring | .[:400]), truncated:true} end end end end;
    . as $e | ($bf[0] // {}) as $base | ($pf[0].t // []) as $t | ($pf[0].tl // false) as $tl
    | ([$e.projects[]? | select(type == "object" and (.id | type) == "string")][:$maxd]) as $ps
    | ($ps | map({key:.id, value:h}) | from_entries) as $hp
    | (($e.limits // []) | h) as $hl
    | [$ps[] | select($base.p[.id] != $hp[.id] or (.id as $i | $t | index([$i]) != null)) | .id] as $send
    | ((($base.p // {}) | keys) + $t | unique | map(select($hp[.] == null))) as $gone
    | ($base.l != $hl or $tl) as $sl
    | {generated_at: $e.generated_at, full: ($full == "1"),
       projects: [$ps[] | select(.id as $i | $send | index([$i]) != null) | fit],
       removed: $gone,
       limits: (if $sl then ($e.limits // []) else null end),
       skipped: (([$e.projects[]?] | length) - ($ps | length)),
       _base: {p:$hp, l:$hl, t: ($send + $gone | unique), tl: $sl}}' "$1" > "$3.tmp.$$" 2>/dev/null && mv -f "$3.tmp.$$" "$3" || { rm -f "$3.tmp.$$"; return 1; }
}

# _osrc_phone_sync_tick <owner state dir> <now>: after the tick's export (lib/supervise.sh _sv_tick).
_osrc_phone_sync_tick() {
  local dir="$1" now="$2" d mins last url pay n r l sid="${1##*/}" self="${SCRIPT_PATH:-outsourcerer.sh}"
  [ -s "$dir/hub.json" ] || return 0
  _osrc_phone_off && return 0
  # Only a session with something on the page (owned lanes or its own card) is woken; an empty one
  # keeps its plain `EVENT done all`, and a session that has work will carry the sync for this user.
  [ -n "$(ls -A "$OSRC_HOME/owners/$sid" 2>/dev/null)" ] || [ -f "$OSRC_HOME/hub/projects/$sid.json" ] || return 0
  type _sv_append >/dev/null 2>&1 || return 0
  _osrc_phone_prep 2>/dev/null || return 0
  d="$(_osrc_phone_dir)"; mins="$(_osrc_phone_num "${OSRC_MC_SYNC_MIN:-}" 5)"
  _osrc_phone_lock || return 0     # another session's tick is syncing right now: it covers this user
  last="$(_osrc_phone_num "$(cat "$d/last" 2>/dev/null)" 0)"
  if ! url="$(_osrc_phone_url)"; then
    # Unpinned: ask once a day (OSRC_MC_SYNC_CREATE_HOURS) that one orchestrator create the artifact.
    local ask; ask="$(_osrc_phone_num "$(cat "$d/asked" 2>/dev/null)" 0)"
    if [ $(( now - ask )) -ge $(( $(_osrc_phone_num "${OSRC_MC_SYNC_CREATE_HOURS:-}" 24) * 3600 )) ]; then
      printf '%s\n' "$now" > "$d/asked"
      _sv_append mc-sync phone "no phone artifact yet: publish Mission Control once so it opens on the phone (references/hub.md, On the phone)" \
        "publish lib/hub.html as an artifact, then $self hub link <url> (or: hub link off)" supervise "$sid"
    fi
    _osrc_phone_unlock; return 0
  fi
  [ "$last" -eq 0 ] || [ $(( now - last )) -ge $(( mins * 60 )) ] || { _osrc_phone_unlock; return 0; }
  pay="$d/payload.json"; local base="$d/acked.json" pend="$d/base.pending.json" nxt="$d/payload.next.json" full=0 note='' renag
  if [ -f "$base" ] && ! jq -e 'type == "object"' "$base" >/dev/null 2>&1; then
    mv -f "$base" "$base.corrupt" 2>/dev/null || rm -f "$base"
    note='; the last baseline was unreadable (moved to acked.json.corrupt), so this is a full sync'
  fi
  # A pin newer than the baseline: another version of this tool pinned a different, empty artifact.
  if [ ! -f "$base" ] || [ "$(_osrc_phone_url_file)" -nt "$base" ]; then full=1; fi
  if [ -f "$pend" ] && ! jq -e 'type == "object"' "$pend" >/dev/null 2>&1; then rm -f "$pend"; full=1; fi
  if ! _osrc_phone_payload "$dir/hub.json" "$base" "$nxt" "$full" "$pend"; then
    printf '[outsourcerer] phone sync: could not build the payload from %s; the phone keeps its last state\n' "$dir/hub.json" >&2
    rm -f "$nxt"; _osrc_phone_unlock; return 0
  fi
  n="$(jq '.projects | length' "$nxt")"; r="$(jq '.removed | length' "$nxt")"; l="$(jq '.limits != null' "$nxt")"
  # Nothing differs from what the phone was confirmed to show, and nothing unconfirmed is out there.
  if [ "$n" = 0 ] && [ "$r" = 0 ] && [ "$l" = false ]; then rm -f "$nxt" "$pay" "$pend"; _osrc_phone_unlock; return 0; fi
  # The same changes as the unacked payload already announced: no repeat wake inside
  # OSRC_MC_SYNC_RENAG_MIN (30), then one reminder in case that wake was lost.
  renag="$(_osrc_phone_num "${OSRC_MC_SYNC_RENAG_MIN:-}" 30)"
  if [ -f "$pay" ] && [ -f "$pend" ] && [ $(( now - last )) -lt $(( renag * 60 )) ] \
     && jq -n -e --slurpfile a "$pend" --slurpfile b "$nxt" --slurpfile c "$pay" '($a[0] | {p, l}) == ($b[0]._base | {p, l}) and $a[0].id == $c[0].sync' >/dev/null 2>&1; then
    rm -f "$nxt"; _osrc_phone_unlock; return 0
  fi
  jq -c --argjson id "$now" '._base + {id: $id}' "$nxt" > "$pend.tmp.$$" && mv -f "$pend.tmp.$$" "$pend"
  jq -c --argjson id "$now" 'del(._base) + {sync: $id}' "$nxt" > "$pay.tmp.$$" && mv -f "$pay.tmp.$$" "$pay"
  rm -f "$nxt"; printf '%s\n' "$now" > "$d/last"
  _sv_append mc-sync phone "$n project doc(s), $r removed$([ "$l" = true ] && printf ', limits') changed since the last confirmed phone sync$note" \
    "publish $pay to $url with if_version writes, then $self hub link synced $now (references/hub.md, On the phone)" supervise "$sid"
  _osrc_phone_unlock
}
