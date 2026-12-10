#!/bin/sh
# buzz-acp spawns the agent subprocess as root (root is needed only for
# buzz-acp's own /keys access). Hermes must run as the hermes runtime uid
# (HERMES_UID/10000): the shared $HERMES_HOME (frontdoor-hermes volume) is
# also served by hermes-dashboard as uid 10000, and SQLite WAL state.db
# cannot be shared across two unix users — a root-owned state.db is
# read-only for uid 10000, which trips hermes's writability preflight and
# spams "TUI session store unavailable" while the dashboard loses its
# Sessions/Chat features. setpriv drops privileges while preserving the
# environment buzz-acp passes down (API keys, HERMES_HOME, ...); the stdio
# pipes stay valid across the uid change.
#
# Installed as /usr/local/libexec/hermes (not "opc-hermes-acp.sh") so
# buzz-acp's command-identity normalization keeps reporting harness=hermes
# and applies the hermes default env (HERMES_ACP_SKIP_CONFIGURED_MCP=1).
: "${HERMES_UID:=10000}"
: "${HERMES_GID:=10000}"
# The agent needs a writable HOME (/root is root-owned in this image), so
# point it at the shared home — matching the hermes image where the hermes
# user's home IS /opt/data. Set here, NOT in the entrypoint: entrypoint
# seeds (nix .nix-profile symlink, omp config) must stay at /root, because
# the dashboard's managed-files view resolves every entry under /opt/data
# and 403s anything escaping it ("Path outside managed files root").
export HOME="${HERMES_HOME:-/opt/data}"
# Establish the runtime paths here as well: a root exec's /creds defaults
# must not leak into ACP agents. Tokens stay in files across Hermes's
# terminal-environment scrubbing.
. /usr/local/bin/opc-gh-seed.sh
# The resident gateway (started by opc-gateway-supervisor.sh through this same
# wrapper) carries the agent git identity as GIT_CONFIG_GLOBAL; opc_gh_env
# would point it back at the plain gh config. That file [include]s the gh
# config, so keeping it loses nothing. Only that exact path is kept: any other
# caller value is replaced as before.
_opc_agent_git="${HOME}/.opc/git/config"
_opc_keep_git=""
[ "${GIT_CONFIG_GLOBAL:-}" = "$_opc_agent_git" ] && _opc_keep_git=1
opc_gh_env
[ -n "$_opc_keep_git" ] && export GIT_CONFIG_GLOBAL="$_opc_agent_git"
unset _opc_agent_git _opc_keep_git
# Only the per-conversation ACP client is attach-only (hermes-opc-gateway-guards
# patch): it must never spawn the chief's gateway, the supervisor owns that.
# The supervisor's `gateway run` goes through this wrapper too and must start.
if [ "${1:-}" = acp ]; then
    export OPC_HERMES_GATEWAY_ATTACH_ONLY=1
fi
# Explicit numeric --groups (not --init-groups): the buzz image has no passwd
# entry for uid 10000, and setpriv's initgroups lookup refuses unknown users.
# It was --clear-groups until agents needed to install nix packages: gid 3000
# (`nixagents`) is what grants write access to the shared nix profile on the
# opc-nix volume, and --clear-groups would drop exactly that. Numeric because
# the volume is shared across images and the kernel compares the number.
: "${NIXAGENTS_GID:=3000}"
# Already the runtime uid: the gateway supervisor drops privileges itself (it
# writes into the agent's home) and starts the gateway through this wrapper;
# setpriv --groups would fail without root, and its groups are already set.
if [ "$(id -u)" = "$HERMES_UID" ]; then
    exec /opt/hermes-src/.venv/bin/hermes "$@"
fi
exec setpriv --reuid="$HERMES_UID" --regid="$HERMES_GID" --groups "$NIXAGENTS_GID" \
    /opt/hermes-src/.venv/bin/hermes "$@"
