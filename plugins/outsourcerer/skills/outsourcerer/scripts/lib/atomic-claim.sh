#!/usr/bin/env bash
# Do not trust external mkdir's status: some implementations accept EEXIST.
# Perl and Python expose the single atomic mkdir syscall without adding files
# to the directory, so existing rmdir-based releases and stale recovery work.
_osrc_atomic_mkdir() {
  # Exit 73 means "the interpreter RAN and its single mkdir syscall refused" (EEXIST under
  # contention, or any other reason): that verdict is final. Any other non-zero status means
  # the interpreter itself is unusable, and only then may the next mechanism be tried.
  # Re-deriving "refused vs broken" from a later [ -e ] check is a race: a holder can release
  # (rm -rf) the directory between our failed mkdir and that check, which sent contenders down
  # to the shell fallback and, on uutils hosts, printed a false "requires Perl or Python 3"
  # diagnostic into dispatch stderr (CI run 43751567057, test_devin_grant_lock_share).
  local rc
  if command -v perl >/dev/null 2>&1; then
    rc=0; ( umask 077; perl -e 'mkdir($ARGV[0], 0700) or exit 73; exit 0' "$1" ) 2>/dev/null || rc=$?
    case "$rc" in 0) return 0 ;; 73) return 1 ;; esac
    [ ! -e "$1" ] && [ ! -L "$1" ] || return 1
  fi
  if command -v python3 >/dev/null 2>&1; then
    rc=0; ( umask 077; python3 -I -c '
import os, sys
try:
    os.mkdir(sys.argv[1], 0o700)
except OSError:
    sys.exit(73)' "$1" ) 2>/dev/null || rc=$?
    case "$rc" in 0) return 0 ;; 73) return 1 ;; esac
    [ ! -e "$1" ] && [ ! -L "$1" ] || return 1
  fi
  # Only implementations known to use an exclusive mkdir syscall are safe.
  local version system
  system="$(uname -s 2>/dev/null)"
  case "$system" in
    Darwin|FreeBSD|OpenBSD|NetBSD|DragonFly) ( umask 077; /bin/mkdir "$1" ) 2>/dev/null; return $? ;;
  esac
  version="$(LC_ALL=C mkdir --version 2>/dev/null)" || version=""
  case "$version" in
    *uutils*|*Uutils*) printf 'outsourcerer: cannot claim %s: uutils mkdir requires working Perl or Python 3.\n' "$1" >&2; return 1 ;;
    *'GNU coreutils'*) ( umask 077; mkdir "$1" ) 2>/dev/null; return $? ;;
  esac
  printf 'outsourcerer: cannot claim %s: mkdir is not a known atomic implementation; install Perl or Python 3.\n' "$1" >&2
  return 1
}

# _osrc_lock_break <lock-dir> <pid-judged-dead> <max-age>: remove a left-behind lock. Two waiters that both judged
# it dead could each remove it, the second one deleting the lock the first had just made. Only one breaker
# works at a time, and it looks again first. 0 = removed.
_osrc_lock_break() {
  local lk="$1" b="$1.break" p="" m rc=1
  if ! _osrc_atomic_mkdir "$b"; then   # a breaker needs far less than 30 s: an older one was killed
    m="$(stat -c %Y "$b" 2>/dev/null || stat -f %m "$b" 2>/dev/null)"
    case "$m" in ''|*[!0-9]*) ;; *) [ $(( $(date +%s) - m )) -le 30 ] || rmdir "$b" 2>/dev/null ;; esac
    return 1
  fi
  { IFS= read -r p < "$lk/pid"; } 2>/dev/null
  m="$(stat -c %Y "$lk" 2>/dev/null || stat -f %m "$lk" 2>/dev/null)"; case "$m" in ''|*[!0-9]*) m="" ;; esac
  if [ "$p" = "$2" ] && [ -n "$m" ] && { { [ -n "$p" ] && ! kill -0 "$p" 2>/dev/null; } || [ $(( $(date +%s) - m )) -gt "$3" ]; }; then
    rm -rf "$lk" 2>/dev/null && rc=0
  fi
  rmdir "$b" 2>/dev/null
  return "$rc"
}
