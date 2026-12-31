#!/usr/bin/env bash
# Check before taking locks or creating files, including dangling links.
_osrc_lane_paths() {
  local path
  for path in "$@"; do   # the state home itself may be a link (another disk)
    if [ -L "$path" ]; then
      echo "lane: refusing linked path $path" >&2
      return 1
    fi
  done
}

_osrc_checks_safe() {
  _osrc_lane_paths "$OSRC_HOME/remote" "$OSRC_HOME/remote/checks" "$OSRC_HOME/remote/checks/$1" "${@:2}"
}

_osrc_proof_safe() {
  local d="$OSRC_HOME/proof/$1"
  _osrc_lane_paths "$OSRC_HOME/proof" "$d" "$d"/{base.json,proof.json,rounds.json,needs-you.json,SENDBACK.md,blocked.json}
}

# Pin each directory before deleting anything. A parent replaced between a
# shell test and rm must never redirect cleanup into the replacement.
_osrc_lane_cleanup() {
  python3 -I - "$OSRC_HOME" "$@" <<'PY'
import os
import re
import shutil
import stat
import sys
import time

home, action, lane = sys.argv[1:]
if not re.fullmatch(r"[A-Za-z0-9_-][A-Za-z0-9._-]{0,63}", lane):
    sys.exit("lane: invalid cleanup target")

def inspect(name):
    info = os.lstat(name)
    if stat.S_ISLNK(info.st_mode) or getattr(info, "st_file_attributes", 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT:
        sys.exit("lane: refusing linked path " + os.path.abspath(name))

def enter(name):
    inspect(name)
    if os.name == "nt":
        os.chdir(name)
    else:
        fd = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            os.fchdir(fd)
        finally:
            os.close(fd)

try:
    os.chdir(home)
    if action == "checks":
        enter("remote")
        enter("checks")
        inspect(lane)
        for left in (2, 1, 0):   # a check still running can add a file meanwhile
            try:
                shutil.rmtree(lane)
                break
            except FileNotFoundError:
                if not os.path.lexists(lane):
                    break
            except OSError:
                if not left:
                    raise
            time.sleep(.2)
    elif action in ("proof", "reset"):
        enter("proof")
        enter(lane)
        names = ["needs-you.json"]
        if action == "proof":
            names.extend(["base.json", "proof.json", "rounds.json", "SENDBACK.md", "blocked.json"])
        present = [n for n in names if os.path.lexists(n)]
        for name in present:
            inspect(name)
        for name in present:
            os.unlink(name)
    else:
        sys.exit("lane: unknown cleanup action")
except FileNotFoundError:
    pass
except OSError as exc:
    sys.exit(f"lane: cannot safely clean {action} for {lane}: {exc}")
PY
}
