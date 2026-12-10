#!/bin/sh
# opc-gateway-supervisor.sh — keeps the chief of staff's resident Hermes gateway up.
#
# Started once by frontdoor-entrypoint.sh (setsid, background). It is the
# ONLY thing that starts the frontdoor gateway: `hermes acp` is attach-only
# (OPC_HERMES_GATEWAY_ATTACH_ONLY, set by the wrapper for `acp` only) and the
# gateway never runs with --replace.
#
# Exit contract of `hermes gateway run --external-supervisor`
# (upstream gateway/restart.py):
#   75  EX_TEMPFAIL  drain/reload asked for a restart → rerun at once
#   78  EX_CONFIG    fatal configuration → stop for good, say so loudly. The
#                    container stays up: buzz-acp is the main process and Buzz
#                    keeps answering only if a gateway runs, so a FATAL line in
#                    the log is the signal to look.
#   0 / other        → back off 1, 2, 4 … 30 s, then rerun
# One child at a time: the loop waits for it before deciding anything.
#
# Environment: the turn runs inside this gateway, so what the gateway inherits
# is what every turn sees (spec §2). Dropped: the agent's Buzz key and relay
# (they would wake the upstream Buzz platform adapter and bypass the OPC event
# gate), the plaintext dashboard password, the attach-only flag, and every
# GIT_CONFIG_* env entry (the identity lives in the file opc-agent-gitconfig.sh
# wrote). Added: the static env buzz-acp used to give the hermes harness.
#
# Output: gateway stdout/stderr and this script's own lines go to one file,
# $OPC_GATEWAY_LOG (default <home>/logs/gateway-supervisor.log). Status lines
# also go to stderr, i.e. `docker compose logs frontdoor`. agent.log is NOT
# used: buzz-acp's tee already writes it.
#
# Runs as uid 10000 (+ gid 3000 nixagents, which the gateway needs for nix),
# never as root: started as root, it re-executes itself under setpriv first.
# Its log lives in the agent's home and the gateway (the agent) runs alongside
# it, so a root supervisor would append to — or create through — whatever
# symlink the agent left at the log path, on every restart the agent can ask
# for. The wrapper (/usr/local/libexec/hermes) execs hermes directly when it is
# already that uid.
set -u

if [ "$(id -u)" = 0 ]; then
    exec setpriv --reuid="${HERMES_UID:-10000}" --regid="${HERMES_GID:-10000}" \
        --groups "${NIXAGENTS_GID:-3000}" "$0" "$@"
fi

HH="${HERMES_HOME:-/opt/data}"
LOG="${OPC_GATEWAY_LOG:-$HH/logs/gateway-supervisor.log}"
GATEWAY="/usr/local/libexec/hermes"
LOG_MAX_BYTES=5242880

# The agent git config path, handed over by the entrypoint. Without it fall back
# to the existing global (gh credentials) rather than to no git config at all.
_agent_git="${OPC_AGENT_GIT_CONFIG_GLOBAL:-${GIT_CONFIG_GLOBAL:-}}"

unset BUZZ_PRIVATE_KEY BUZZ_RELAY_URL NOSTR_PRIVATE_KEY GIT_CONFIG_PARAMETERS \
      HERMES_DASHBOARD_BASIC_AUTH_PASSWORD HERMES_DASHBOARD_PASSWORD \
      OPC_HERMES_GATEWAY_ATTACH_ONLY OPC_AGENT_GIT_CONFIG_GLOBAL
for _v in $(env | sed -n 's/^\(GIT_CONFIG_[A-Za-z0-9_]*\)=.*/\1/p'); do
    unset "$_v"
done
unset _v

export BUZZ_OUTPUT_FORMAT=agent \
       HERMES_ACP_SKIP_CONFIGURED_MCP=1 \
       GIT_TERMINAL_PROMPT=0 \
       BUZZ_GIT_IDENTITY=agent \
       HERMES_DISABLE_LAZY_INSTALLS=1
[ -n "$_agent_git" ] && export GIT_CONFIG_GLOBAL="$_agent_git"
unset _agent_git
# git-credential-nostr / git-sign-nostr (argv0-dispatched buzz-acp links).
export PATH="/usr/local/libexec/opc-git:$PATH"
# Managed scope (/etc/hermes/config.yaml) expands these with ${VAR}; an UNSET
# variable stays a literal "${…}", and a literal public_url switches the Webapp
# off. Defined-but-empty is what upstream reads as "not configured".
export HERMES_WEBAPP_PUBLIC_URL="${HERMES_WEBAPP_PUBLIC_URL:-}" \
       HERMES_DASHBOARD_BASIC_AUTH_USERNAME="${HERMES_DASHBOARD_BASIC_AUTH_USERNAME:-}" \
       HERMES_DASHBOARD_BASIC_AUTH_PASSWORD_HASH="${HERMES_DASHBOARD_BASIC_AUTH_PASSWORD_HASH:-}"

_logdir="$(dirname "$LOG")"
[ -d "$_logdir" ] || mkdir -p "$_logdir"
unset _logdir

say() {
    _line="[gateway-supervisor] $(date -u +%Y-%m-%dT%H:%M:%SZ) $*"
    echo "$_line" >&2
    echo "$_line" >> "$LOG"
}

child=""
stop() {
    say "signal received; stopping gateway${child:+ pid $child}"
    [ -n "$child" ] && kill -TERM "$child" 2>/dev/null && wait "$child" 2>/dev/null
    exit 0
}
trap stop TERM INT

backoff=1
while :; do
    if [ -f "$LOG" ] && [ "$(wc -c < "$LOG")" -gt "$LOG_MAX_BYTES" ]; then
        mv -f "$LOG" "$LOG.1"
    fi
    say "starting: $GATEWAY gateway run --external-supervisor"
    started="$(date +%s)"
    "$GATEWAY" gateway run --external-supervisor >> "$LOG" 2>&1 &
    child=$!
    wait "$child"
    rc=$?
    child=""
    case "$rc" in
        75)
            say "gateway exited 75 (restart requested); restarting now"
            backoff=1
            continue
            ;;
        78)
            say "FATAL exit 78 (fatal configuration); not restarting. Fix the config, then restart the frontdoor container."
            exit 0
            ;;
    esac
    # A gateway that ran for a while earned a fresh backoff.
    [ $(( $(date +%s) - started )) -ge 60 ] && backoff=1
    say "gateway exited $rc; restarting in ${backoff}s"
    sleep "$backoff"
    backoff=$(( backoff * 2 ))
    [ "$backoff" -gt 30 ] && backoff=30
done
