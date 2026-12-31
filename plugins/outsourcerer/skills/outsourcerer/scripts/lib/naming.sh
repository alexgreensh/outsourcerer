# lib/naming.sh — names a person can hold. Aliases only: every old name keeps working, silently.
#
#   _osrc_name_resolve <verb> [args...]  -> sets _OSRC_NAMED to the canonical argv. main() runs it
#                                           once, after the global flags, so an alias reaches the
#                                           SAME dispatch arm (and the same preflight/guard tiers)
#                                           as the name it stands for.
#   _osrc_names_help                     -> the alias block printed at the end of --help.
#
#   _osrc_help_only <verb> [args...]     -> prints a launching verb's help when the args ask for it (rc 0),
#                                           so `bg --help` can never start a job on the word "--help".
#
# The table (alias -> canonical):
#   checkin                -> brief            (the session-start check-in)
#   advisors               -> second-opinion   (ask two cheap models; they disagree -> escalate)
#   spend                  -> tab              (the Tab: what it cost, what it saved)
#   supervise --install    -> watcher install  (one watcher word: supervise)
#   supervise --uninstall  -> watcher uninstall
#   connect codex|droid|cursor|hermes -> parity-<host>;  connect devin -> parity
# Driving-mode names (autopilot | ask-first | hybrid) live in cmd_mode itself, since the menu and
# other callers reach it directly; the stored value stays auto|manual|hybrid.
#
# Sourced by outsourcerer.sh; defines functions only, runs nothing at load time. Bash 3.2.

_OSRC_CONNECT_HOSTS="codex droid cursor hermes devin"

_osrc_connect_usage() {
  printf 'usage: %s connect <host>   install Outsourcerer into another agent host\n' "${SCRIPT_PATH:-outsourcerer.sh}"
  printf '  hosts: %s\n' "$_OSRC_CONNECT_HOSTS"
  printf '  connect codex|droid|cursor|hermes = parity-<host>;  connect devin = parity (skills + MCP into Devin)\n'
}

_osrc_name_resolve() {
  _OSRC_NAMED=("$@")
  local verb="${1:-}"
  case "$verb" in
    checkin)  _OSRC_NAMED[0]=brief ;;
    advisors) _OSRC_NAMED[0]=second-opinion ;;
    spend)    _OSRC_NAMED[0]=tab ;;
    supervise)
      case "${2:-}" in
        --install|--uninstall) [ "$#" -eq 2 ] || die "supervise ${2}: takes no other arguments (it installs the per-user watcher)"
                               _OSRC_NAMED=(watcher "${2#--}") ;;
      esac ;;
    connect)
      case "${2:-}" in
        ""|-h|--help|help) _osrc_connect_usage; exit 0 ;;
        codex|droid|cursor|hermes) [ "$#" -eq 2 ] || die "connect $2: takes no other arguments"; _OSRC_NAMED=("parity-$2") ;;
        devin) [ "$#" -eq 2 ] || die "connect devin: takes no other arguments"; _OSRC_NAMED=(parity) ;;
        *) _osrc_connect_usage >&2; die "connect: unknown host '$2' (use: $_OSRC_CONNECT_HOSTS)" ;;
      esac ;;
  esac
  return 0
}

_osrc_names_help() {
  cat <<'EOF'

Names to hold (old names keep working):
  Watch your work:   supervise              (supervise --install sets up the per-user watcher = watcher install)
  Desktop pop-ups:   notify on | off | status   (off by default)
  Three views:       mc (Mission Control, the page) · fleet (terminal list) · tab, also `spend` (money)
  Driving modes:     mode autopilot | ask-first | hybrid   (auto / manual / A-B-C still accepted)
  Start a session:   checkin                (= brief)
  Ask the advisors:  advisors "<question>"  (= second-opinion)
  Other hosts:       connect codex|droid|cursor|hermes|devin   (= parity-<host>, parity)
EOF
}

# The whole message is the word --help, so it is a question for us. Inside a longer text it is text.
_osrc_help_message() {
  local what="$1"; shift
  [ "$what" != "lane msg" ] || [ "$#" -ne 2 ] || shift   # lane msg <to> --help
  [ "$#" -eq 1 ] || return 1
  case "$1" in -h|--help) ;; *) return 1 ;; esac
  case "$what" in
    "lane msg") echo 'usage: outsourcerer lane msg [<to>|all|orchestrator] "<text>"   No recipient means all.' ;;
    "session send") echo 'usage: outsourcerer session send "<text>"   Types the text into the running session.' ;;
    "session answer") echo 'usage: outsourcerer session answer [y|n|<number>|<label>]   No choice lists the open menu.' ;;
  esac
  echo 'Nothing was sent.'
}

_osrc_help_only() {
  local verb="$1" a; shift
  case "$verb" in
    run|explore|research|edit|yolo|bg|fanout|crew|continue|cont|image|second-opinion) ;;
    lane|session)
      case "$verb:${1:-}" in
        session:start) ;;
        lane:msg|session:send|session:answer) _osrc_help_message "$verb $1" "${@:2}"; return ;;
        *) return 1 ;;
      esac ;;
    *) return 1 ;;
  esac
  for a in "$@"; do
    case "$a" in
      --) return 1 ;;   # what follows is task text
      -h|--help)
        printf 'usage: outsourcerer %s [flags] "<task>"   Nothing was started.\n' "${verb/#session/session start}"
        awk -v v="$verb" 'NR > 1 && !/^#/ { exit }
          /^#   [a-z]/ { split($2, n, /[|[]/); on = 0; for (i in n) if (n[i] == v) on = 1 }
          !/^#    ? ? ? *[^ ]/ { on = 0 }
          on { sub(/^# ?/, ""); print }' "$0"
        echo 'All commands: outsourcerer --help'
        return 0 ;;
    esac
  done
  return 1
}
