# cc-plan-read.sh: does `claude auth status` prove a claude.ai PLAN login? (moved from lib/spend.sh)
# Sourced by outsourcerer.sh's lib/*.sh glob. If this file failed to load, _osrc_claude_plan_login is
# missing, the cc lane reads `unknown`, and the spend gate asks: the safe side.
#
# _osrc_claude_plan_login -> rc0 ONLY when `claude auth status` proves a claude.ai PLAN
# login. The CLI's exit code is captured FIRST: a non-zero exit is not proof even if
# JSON was printed (rc1 -> billing unknown, the spend gate asks). The CLI pretty-prints
# its status (JSON.stringify(_, null, 2) — ~16 indented lines), so the WHOLE output is
# parsed as a JSON stream, never line-by-line: sed drops anything before the first line
# that opens a JSON object (a warning banner cannot poison the parse) and jq's stream
# reader takes the first object via first(), which stops before any trailing junk the
# CLI may print after the payload (update notices, stub PONG lines). That object must carry loggedIn==true,
# authMethod=="claude.ai", apiProvider=="firstParty", apiKeySource==null (a key/helper
# source configured beside the plan login bills per-use — the CLI reports it in this
# field, covering settings.local.json and project settings the file check cannot see),
# and a subscriptionType that is a known plan (pro|max|team|enterprise,
# case-insensitive) or a variant starting with one (max_20x); anything else is not
# proof. KNOWN LIMIT (r11 F6, as specified): the prefix rule trusts names nobody has
# seen — pro_api or team_premium classify plan while "maximum" does not. If tighter
# proof is ever wanted the CLI's planTier field is the candidate; until then the
# prefix list is the documented contract. jq emits only the verdict word or nothing — email, org, ids and tokens are
# never printed, cached or logged. A credentials file or keychain entry existing proves
# a login was once written, not what it bills, so neither is consulted. The probe runs
# under _osrc_envrun -u CLAUDECODE so an orchestrator's nested-session marker cannot
# make the CLI misreport its login.
#
# D14 (slow read under load): 21 parallel launches passed while one identical launch timed out on
# `claude auth status` and read `unknown`, so the spend gate refused a plan session. A read that did
# not ANSWER (timed out) is not evidence, so it is retried once with a longer bound
# (OSRC_CC_PLAN_RETRY_TIMEOUT, 15s). If that also times out, the last PLAN verdict for the same
# config dir is reused when it is younger than OSRC_CC_PLAN_CACHE_TTL (900s; 0 turns reuse off).
# Only a timeout falls back: a CLI that answers "not a plan" (or exits non-zero any other way) is
# believed at once and clears the stored reading. Per-use evidence (API keys, redirects, settings
# helpers) is still checked fresh by osrc_lane_billing BEFORE this probe runs, so a reused reading
# can never hide a key added since. The stored file holds only an epoch, never account details.

# _osrc_cc_plan_parse <auth-status-output> -> rc0 when the JSON proves a plan login (rules above).
_osrc_cc_plan_parse() {
  local _out="$1"
  [ "$(printf '%s\n' "$_out" | sed -n '/^[[:space:]]*{/,$p' | jq -n -r '
    first(inputs | objects) |
    if (.loggedIn == true) and (.authMethod == "claude.ai") and (.apiProvider == "firstParty")
       and (.apiKeySource == null)
       and ((.subscriptionType | tostring | ascii_downcase) as $st |
            ($st == "pro" or $st == "max" or $st == "team" or $st == "enterprise"
             or ($st | (startswith("pro_") or startswith("pro-") or startswith("max_") or startswith("max-")
                        or startswith("team_") or startswith("team-") or startswith("enterprise_") or startswith("enterprise-")))))
    then "plan" else "" end' 2>/dev/null)" = "plan" ]
}

# _osrc_cc_plan_store -> the last-good-reading file for the active Claude config dir.
_osrc_cc_plan_store() {
  local key
  key="$(printf '%s' "${CLAUDE_CONFIG_DIR:-$HOME/.claude}" | cksum | cut -d' ' -f1)"
  printf '%s/cache/cc-plan.%s' "$OSRC_HOME" "$key"
}

_osrc_claude_plan_login() {
  have claude && have jq || return 1
  local _out _rc f t ttl age
  _out="$(_osrc_envrun -u CLAUDECODE _timeout "${OSRC_BRIEF_TIMEOUT:-5}" claude auth status 2>/dev/null)"; _rc=$?
  if [ "$_rc" -eq 124 ]; then
    _out="$(_osrc_envrun -u CLAUDECODE _timeout "${OSRC_CC_PLAN_RETRY_TIMEOUT:-15}" claude auth status 2>/dev/null)"; _rc=$?
  fi
  f="$(_osrc_cc_plan_store)"
  if [ "$_rc" -eq 124 ]; then
    ttl="${OSRC_CC_PLAN_CACHE_TTL:-900}"; case "$ttl" in ''|*[!0-9]*) ttl=900 ;; esac
    [ "$ttl" -gt 0 ] && [ -f "$f" ] || return 1
    IFS= read -r t < "$f" 2>/dev/null || return 1
    case "$t" in ''|*[!0-9]*) return 1 ;; esac
    age=$(( $(date +%s) - t ))
    [ "$age" -ge 0 ] && [ "$age" -lt "$ttl" ] || return 1
    printf 'outsourcerer: claude auth status did not answer in time; using the plan reading from %ss ago (OSRC_CC_PLAN_CACHE_TTL)\n' "$age" >&2
    return 0
  fi
  if [ "$_rc" -eq 0 ] && _osrc_cc_plan_parse "$_out"; then
    mkdir -p "${f%/*}" 2>/dev/null && date +%s > "$f.$$" 2>/dev/null && mv -f "$f.$$" "$f" 2>/dev/null || rm -f "$f.$$" 2>/dev/null
    return 0
  fi
  rm -f "$f" 2>/dev/null
  return 1
}
