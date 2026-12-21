#!/usr/bin/env bash
# lib/hub-phone.sh -- Mission Control on the phone, server half (references/hub.md "On the phone").
# One permanent private claude.ai artifact per user. Its URL lives in ONE file,
# $OSRC_HOME/hub/artifact-url; every orchestrator in every session reads it and writes to that
# artifact only. `hub link <url>` pins it once (a different URL is refused while one is pinned).
# The supervise tick calls _osrc_phone_sync_tick: when the export changed and the last sync is older
# than OSRC_MC_SYNC_MIN (5) minutes, it writes a capped payload (changed docs only) and appends ONE
# `mc-sync` wake event for the session whose tick won the per-user lock. The orchestrator then
# publishes the payload with if_version writes (the page and the data tool live on its side).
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

_osrc_phone_lock() { # take the per-user lock; a lock older than 120 s (a killed holder) is taken over
  local lk; lk="$(_osrc_phone_dir)/lock"
  _osrc_atomic_mkdir "$lk" && return 0
  [ -n "$(find "$lk" -maxdepth 0 -mmin +2 2>/dev/null)" ] || return 1
  rm -rf "$lk" 2>/dev/null; _osrc_atomic_mkdir "$lk"
}
_osrc_phone_unlock() { rm -rf "$(_osrc_phone_dir)/lock" 2>/dev/null; }
_osrc_phone_prep() { # make the hub/mc-sync folder, refusing symlinks on the way
  local h="$OSRC_HOME/hub" d; d="$(_osrc_phone_dir)"
  [ ! -L "$h" ] && [ ! -L "$d" ] || { echo "hub link: $d or its parent is a symlink, refusing" >&2; return 1; }
  mkdir -p "$d" 2>/dev/null && chmod 700 "$d" 2>/dev/null; [ -d "$d" ]
}

# cmd_hub_link [<url> | off | on | --clear | --force <url>]: print, pin, or switch phone sync off/on.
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
             rm -f "$f" "$(_osrc_phone_dir)/base.json"; _osrc_phone_unlock; echo "Phone artifact unpinned."; return 0 ;;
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
  rm -f "$(_osrc_phone_dir)/base.json" "$(_osrc_phone_dir)/off"   # a new artifact starts empty: the next sync sends every doc
  _osrc_phone_unlock
  printf 'Pinned. %s\n' "$(_osrc_phone_say)"
}

# _osrc_phone_payload <export.json> <base.json|-> <out> <full 0|1>: the capped sync payload.
# Change detection ignores clocks (keys ending At/_at, ages, "updated" stamps), so a tick that only
# moved time sends nothing. Caps: OSRC_MC_SYNC_MAX_DOCS (40) projects, OSRC_MC_SYNC_DOC_MAX (48000)
# bytes per doc (history then lanes then board trimmed, then a stub), limits only when they changed.
# Shipped projects older than the export's 7 days are already gone from it, so they land in `removed`.
_osrc_phone_payload() {
  local maxd maxb base='{}'
  maxd="$(_osrc_phone_num "${OSRC_MC_SYNC_MAX_DOCS:-}" 40)"; maxb="$(_osrc_phone_num "${OSRC_MC_SYNC_DOC_MAX:-}" 48000)"
  [ "$4" = 0 ] && [ -f "$2" ] && base="$(cat "$2")"
  jq -c --argjson base "$base" --argjson maxd "$maxd" --argjson maxb "$maxb" --arg full "$4" '
    def calm: walk(if type == "object" then with_entries(select(.key | test("(At|_at|_s|Min|MinAgo|^updated|^age|^exported|^generated|^checked)$|^(updated|age|idle)") | not)) else . end);
    def h: calm | tojson;
    def fit: if (tojson | length) <= $maxb then . else
        (. + {truncated:true} | del(.history)) as $a | if ($a | tojson | length) <= $maxb then $a else
        ($a + {lanes: ((.lanes // [])[:20])}) as $b | if ($b | tojson | length) <= $maxb then $b else
        ($b | del(.boardTracks, .flow, .themes, .members)) as $c | if ($c | tojson | length) <= $maxb then $c else
        {id, name, status, pct, next, summary: ((.summary // "") | tostring | .[:400]), truncated:true} end end end end;
    . as $e
    | ([$e.projects[]? | select(type == "object" and (.id | type) == "string")][:$maxd]) as $ps
    | ($ps | map({key:.id, value:h}) | from_entries) as $hp
    | (($e.limits // []) | h) as $hl
    | {generated_at: $e.generated_at, full: ($full == "1"),
       projects: [$ps[] | select($base.p[.id] != $hp[.id]) | fit],
       removed: [($base.p // {}) | keys[] | select($hp[.] == null)],
       limits: (if $base.l == $hl then null else ($e.limits // []) end),
       skipped: (([$e.projects[]?] | length) - ($ps | length)),
       _base: {p:$hp, l:$hl}}' "$1" > "$3.tmp.$$" 2>/dev/null && mv -f "$3.tmp.$$" "$3" || { rm -f "$3.tmp.$$"; return 1; }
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
  pay="$d/payload.json"
  local full=0; [ -f "$d/base.json" ] || full=1
  _osrc_phone_payload "$dir/hub.json" "$d/base.json" "$pay" "$full" || { _osrc_phone_unlock; return 0; }
  n="$(jq '.projects | length' "$pay")"; r="$(jq '.removed | length' "$pay")"; l="$(jq '.limits != null' "$pay")"
  if [ "$n" = 0 ] && [ "$r" = 0 ] && [ "$l" = false ]; then rm -f "$pay"; _osrc_phone_unlock; return 0; fi
  jq -c '._base' "$pay" > "$d/base.json.tmp.$$" && mv -f "$d/base.json.tmp.$$" "$d/base.json"
  jq -c 'del(._base)' "$pay" > "$pay.tmp.$$" && mv -f "$pay.tmp.$$" "$pay"
  printf '%s\n' "$now" > "$d/last"
  _sv_append mc-sync phone "$n project doc(s), $r removed$([ "$l" = true ] && printf ', limits') changed since the last phone sync" \
    "publish $pay to $url with if_version writes (references/hub.md, On the phone)" supervise "$sid"
  _osrc_phone_unlock
}
