# Cloud disclosure consent. Only the command that saw the flag or the answer
# may save it. Children inherit permission to run, never permission to save.
OSRC_CONSENT_FILE="$OSRC_HOME/cloud-consent"
unset _OSRC_CLOUD_FLAG

_cloud_consent_saved() {
  [ ! -L "$OSRC_CONSENT_FILE" ] && [ -f "$OSRC_CONSENT_FILE" ]
}

_cloud_consent_ok() {
  [ "${OSRC_CLOUD_ACK:-}" != 0 ] && _cloud_consent_saved || return 1
  export OSRC_CLOUD_CONSENT=granted
}

_cloud_consent_persist() {
  _cloud_consent_saved && return 0
  _mkdir_private "$OSRC_HOME" || return 1
  [ ! -e "$OSRC_CONSENT_FILE" ] && [ ! -L "$OSRC_CONSENT_FILE" ] || return 1
  # Publish a complete record without replacing a concurrent first grant.
  local tmp
  tmp="$(mktemp "$OSRC_HOME/.consent.XXXXXX")" || return 1
  if printf 'granted-at: %s\nby: %s\nscope: cloud-disclosure ack (secret-scan still runs per delegation)\nrevoke: %s consent revoke\n' \
      "$(date '+%Y-%m-%dT%H:%M:%S%z')" "${USER:-unknown}" "$0" > "$tmp"; then
    ln "$tmp" "$OSRC_CONSENT_FILE" 2>/dev/null || :
  fi
  rm -f "$tmp"
  _cloud_consent_saved
}

_cloud_ack_run() {
  [ "${OSRC_CLOUD_ACK:-}" != 0 ] || die "CLOUD GATE: OSRC_CLOUD_ACK=0 refuses this cloud launch."
  export OSRC_CLOUD_ACK=1 OSRC_CLOUD_CONSENT=one-run
}

_cloud_ack_flag() {
  [ "${OSRC_CLOUD_ACK:-}" != 0 ] || return 0
  _cloud_ack_run
  # Route retries and delegates may parse the same argv again.
  [ "${_OSRC_CLOUD_FLAG:-}" = consumed ] || _OSRC_CLOUD_FLAG=pending
}

_cloud_ack_save() {
  _cloud_ack_run
  _OSRC_CLOUD_FLAG=consumed
  _cloud_consent_persist || echo "CLOUD GATE: could not save $OSRC_CONSENT_FILE. Consent covers this run only." >&2
}

_cloud_ack_commit_flag() {
  [ "${_OSRC_CLOUD_FLAG:-}" = pending ] && [ "${OSRC_CLOUD_ACK:-}" = 1 ] || return 0
  _cloud_ack_save
}

_cloud_ack_check() {
  case "${OSRC_CLOUD_ACK:-}" in
    0) die "CLOUD GATE: OSRC_CLOUD_ACK=0 refuses this cloud launch." ;;
    1) _cloud_ack_commit_flag; _cloud_ack_run; return 0 ;;
  esac
  _cloud_consent_ok && return 0
  # A nested launch must not prompt again after a revoke, even on a tty.
  [ "${OSRC_CLOUD_CONSENT:-}" != granted ] || die "CLOUD GATE: remembered consent was revoked or is no longer available."
  return 1
}

# In-process retries can bypass route_delegate after a transport failure.
_cloud_ack_recheck() {
  _cloud_ack_check || die "CLOUD GATE: no consent for a cloud retry."
}

# tmux may have kept a different environment since its server started.
_cloud_pane_env() {
  printf 'OSRC_HOME=%s OSRC_CLOUD_ACK=%s OSRC_CLOUD_CONSENT=%s OSRC_CLOUD_ACKED=%s' \
    "$(_osrc_q "$OSRC_HOME")" "$(_osrc_q "${OSRC_CLOUD_ACK:-}")" "$(_osrc_q "${OSRC_CLOUD_CONSENT:-}")" "$(_osrc_q "${OSRC_CLOUD_ACKED:-}")"
}

cmd_consent() {
  case "${1:-status}" in
    status)
      if _cloud_consent_saved; then
        echo "cloud consent: GRANTED (remembered)"
        sed 's/^/  /' "$OSRC_CONSENT_FILE"
      else
        echo "cloud consent: not granted. Answer yes or pass --cloud-ack to remember consent."
      fi ;;
    grant)
      [ "${OSRC_CLOUD_ACK:-}" != 0 ] || die "CLOUD GATE: unset OSRC_CLOUD_ACK=0 before granting consent."
      _cloud_consent_persist || die "cloud consent: could not save $OSRC_CONSENT_FILE"
      echo "cloud consent: granted + remembered in $OSRC_CONSENT_FILE (secret-scan still runs on every delegation). Revoke: $0 consent revoke" ;;
    revoke)
      rm -f "$OSRC_CONSENT_FILE" || die "cloud consent: could not revoke $OSRC_CONSENT_FILE"
      echo "cloud consent: revoked. New cloud launches need consent. Explicit one-run acknowledgments still cover their children." ;;
    *) die "consent: unknown action '${1:-}' (use: status|grant|revoke)" ;;
  esac
}
