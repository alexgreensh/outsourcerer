#!/usr/bin/env bash
# lib/launcher.sh: `install-cli`, the PATH launcher that makes the bare `outsourcerer` command exist.
#
# The README and every hint tell people to type `outsourcerer ...`, but a plugin install puts the
# script deep inside a versioned cache dir that nothing adds to PATH, so the command was "not found".
# install-cli writes a tiny POSIX-sh wrapper (default ~/.local/bin/outsourcerer) that, at RUN time,
# finds the newest live plugin copy and execs it. Run-time resolution is the point: a plugin update
# lands in a new <version>/ dir and orphans the old one, so a wrapper (or symlink) pinned to the
# install-time path would keep running stale code, or nothing once the old dir is pruned.
#
# Safety: the wrapper carries a marker line. install-cli only ever creates a new file or replaces a
# file that has that marker. Anything else at the target (the user's own script, a symlink, another
# tool's binary) is left untouched and reported. `install-cli remove` follows the same rule.
#
#   install-cli [--dir DIR]   write or refresh the launcher (DIR default: ~/.local/bin)
#   install-cli status        where it is, what it resolves to, whether DIR is on your PATH
#   install-cli remove [--dir DIR]  delete it (only if we wrote it)

_OSRC_LAUNCHER_MARK='# outsourcerer-launcher v1: written by `outsourcerer install-cli`. Safe to delete; install-cli rewrites it.'

# The wrapper body. @BAKED@ is replaced with the script path install-cli ran from (shell-quoted).
# Resolution order, first hit wins:
#   1. $OUTSOURCERER_SCRIPT, when set and the file exists (explicit override, e.g. a dev checkout).
#   2. The baked path, when it is NOT inside a plugin cache (a ~/.claude/skills install or a clone
#      the user chose on purpose) and still exists.
#   3. The newest plugin-cache copy: <config>/plugins/cache/*/outsourcerer/<version>/..., skipping
#      versions Claude Code has marked .orphaned_at (superseded); highest version number wins.
#   4. Any cache copy, orphaned or not (better than nothing), then the baked path, then the
#      conventional ~/.claude/skills install.
_osrc_launcher_body() {
  cat <<'WRAPPER'
#!/bin/sh
@MARK@
# Finds the newest installed outsourcerer at run time, so plugin updates need no reinstall.
baked=@BAKED@
cfg="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
rel=skills/outsourcerer/scripts/outsourcerer.sh
pick() { # newest version dir among the given candidates; $1 = 1 to skip orphaned dirs
  skip="$1"; shift
  for s in "$@"; do
    [ -f "$s" ] || continue
    d="${s%/$rel}"
    [ "$skip" = 1 ] && [ -e "$d/.orphaned_at" ] && continue
    printf '%s\t%s\n' "${d##*/}" "$s"
  done | awk -F'\t' '{ n = split($1, v, "."); k = ""; for (i = 1; i <= 4; i++) { x = (i <= n && v[i] ~ /^[0-9]+$/) ? v[i] : 0; k = k sprintf("%09d", x) } print k "\t" $2 }' \
       | sort | tail -n 1 | cut -f 2-
}
if [ -n "${OUTSOURCERER_SCRIPT:-}" ] && [ -f "$OUTSOURCERER_SCRIPT" ]; then s="$OUTSOURCERER_SCRIPT"
else
  case "$baked" in */plugins/cache/*) s="" ;; *) [ -f "$baked" ] && s="$baked" || s="" ;; esac
  [ -n "$s" ] || s="$(pick 1 "$cfg"/plugins/cache/*/outsourcerer/*/$rel)"
  [ -n "$s" ] || s="$(pick 0 "$cfg"/plugins/cache/*/outsourcerer/*/$rel)"
  [ -n "$s" ] || { [ -f "$baked" ] && s="$baked"; }
  [ -n "$s" ] || { [ -f "$cfg/$rel" ] && s="$cfg/$rel"; }
fi
if [ -z "$s" ]; then
  echo "outsourcerer: no installed copy found (looked in $cfg/plugins/cache and $baked)." >&2
  echo "Reinstall the plugin in Claude Code: /plugin install outsourcerer@outsourcerer" >&2
  exit 127
fi
if [ -x "$s" ]; then exec "$s" "$@"; else exec bash "$s" "$@"; fi
WRAPPER
}

# _osrc_launcher_render <baked-script-path> -> the final wrapper text on stdout.
_osrc_launcher_render() {
  # Single quotes, not %q: awk -v strips backslash escapes, which unquoted the path (torture H9).
  local sq="'\\''" q   # via a variable: bash 3.2 keeps escapes in a literal ${//} replacement
  q="'${1//\'/$sq}'"
  _osrc_launcher_body | OSRC_LR_MARK="$_OSRC_LAUNCHER_MARK" OSRC_LR_BAKED="$q" awk '
    function put(s, tag, val,   i) { while ((i = index(s, tag))) s = substr(s, 1, i - 1) val substr(s, i + length(tag)); return s }
    { print put(put($0, "@MARK@", ENVIRON["OSRC_LR_MARK"]), "@BAKED@", ENVIRON["OSRC_LR_BAKED"]) }'
}

# _osrc_launcher_ours <file> -> rc0 when the file is a regular file carrying our marker line.
_osrc_launcher_ours() {
  [ -f "${1:-}" ] && [ ! -L "$1" ] || return 1
  local line; line="$(sed -n 2p "$1" 2>/dev/null)"
  case "$line" in '# outsourcerer-launcher v'*) return 0 ;; esac
  return 1
}

# _osrc_launcher_on_user_path <dir> -> rc0 when DIR is on the PATH the user's shell gave us. The
# engine prepends ~/.local/bin to its own PATH at startup, so for that dir an entry the user really
# has shows up TWICE; one copy is only our own prepend.
_osrc_launcher_on_user_path() {
  local d="${1%/}" n=0 e IFS=:
  for e in $PATH; do [ "${e%/}" = "$d" ] && n=$((n + 1)); done
  if [ "$d" = "${HOME%/}/.local/bin" ]; then [ "$n" -ge 2 ]; else [ "$n" -ge 1 ]; fi
}

_osrc_launcher_dir() {   # parse [--dir DIR] -> prints the target dir
  local d="$HOME/.local/bin"
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --dir) [ -n "${2:-}" ] || die "install-cli: --dir needs a directory"; d="$2"; shift 2 ;;
      --dir=*) d="${1#--dir=}"; shift ;;
      *) die "install-cli: unknown argument '$1' (usage: install-cli [status|remove] [--dir DIR])" ;;
    esac
  done
  case "$d" in /*) ;; *) d="$PWD/$d" ;; esac
  printf '%s\n' "${d%/}"
}

# _osrc_launcher_resolve <wrapper> -> the script path the wrapper would exec right now (it is asked
# by running the wrapper with its final exec line swapped for a print).
_osrc_launcher_resolve() {
  local w="$1"
  [ -f "$w" ] || return 1
  sed 's/^if \[ -x "\$s" \]; then exec .*/printf "%s\\n" "$s"; exit 0/' "$w" | sh -s 2>/dev/null
}

cmd_install_cli() {
  local action=install
  case "${1:-}" in status|remove) action="$1"; shift ;; install) shift ;; esac
  local dir target self
  dir="$(_osrc_launcher_dir "$@")" || exit 1
  target="$dir/outsourcerer"
  self="$(_osrc_realpath "$SCRIPT_PATH" 2>/dev/null)"; [ -n "$self" ] || self="$SCRIPT_PATH"
  case "$action" in
    status)
      if _osrc_launcher_ours "$target"; then
        printf 'launcher: %s (ours)\n  runs: %s\n' "$target" "$(_osrc_launcher_resolve "$target" || echo 'nothing found')"
      elif [ -e "$target" ] || [ -L "$target" ]; then
        printf 'launcher: %s exists but was not written by install-cli; left alone\n' "$target"
      else
        printf 'launcher: not installed (run: %s install-cli)\n' "$0"; return 1
      fi
      _osrc_launcher_on_user_path "$dir" && printf '  on PATH: yes\n' \
        || printf '  on PATH: no. Add to your shell profile: export PATH="%s:$PATH"\n' "$dir"
      return 0 ;;
    remove)
      if _osrc_launcher_ours "$target"; then rm -f "$target" && printf 'removed %s\n' "$target"; return 0; fi
      if [ -e "$target" ] || [ -L "$target" ]; then
        printf 'install-cli: %s was not written by install-cli; not removing it\n' "$target" >&2; return 1
      fi
      printf 'nothing to remove at %s\n' "$target"; return 0 ;;
  esac
  # install
  if [ -L "$target" ] || { [ -e "$target" ] && ! _osrc_launcher_ours "$target"; }; then
    printf 'install-cli: %s already exists and was not written by install-cli. Leaving it untouched.\n' "$target" >&2
    printf '  Remove or rename it yourself, or pick another directory: %s install-cli --dir DIR\n' "$0" >&2
    return 1
  fi
  local body tmp
  body="$(_osrc_launcher_render "$self")"
  mkdir -p "$dir" 2>/dev/null || die "install-cli: cannot create $dir"
  tmp="$dir/.outsourcerer.install.$$"
  { umask 022; printf '%s\n' "$body" > "$tmp"; } 2>/dev/null || { rm -f "$tmp"; die "install-cli: cannot write in $dir"; }
  chmod 755 "$tmp" || { rm -f "$tmp"; die "install-cli: cannot chmod $tmp"; }
  if [ -e "$target" ] || [ -L "$target" ]; then
    # Re-check right before replacing: only ever overwrite our own launcher.
    _osrc_launcher_ours "$target" || { rm -f "$tmp"; die "install-cli: $target changed under us; leaving it untouched"; }
    mv -f "$tmp" "$target" || { rm -f "$tmp"; die "install-cli: cannot replace $target"; }
    printf 'updated %s\n' "$target"
  else
    # ln (not mv) refuses to replace a file that appeared since the check above.
    ln "$tmp" "$target" 2>/dev/null || { rm -f "$tmp"; die "install-cli: $target appeared while installing; leaving it untouched"; }
    rm -f "$tmp"
    printf 'installed %s\n' "$target"
  fi
  printf '  runs: %s (re-resolved on every call, so plugin updates need no reinstall)\n' "$(_osrc_launcher_resolve "$target" || echo "$self")"
  if _osrc_launcher_on_user_path "$dir"; then
    printf '  try it: outsourcerer --version\n'
  else
    printf '  %s is not on your PATH yet. Add this line to your shell profile, then open a new terminal:\n' "$dir"
    printf '    export PATH="%s:$PATH"\n' "$dir"
  fi
}
