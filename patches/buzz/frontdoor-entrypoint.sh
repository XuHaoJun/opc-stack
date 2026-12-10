#!/bin/sh
# Front-door entrypoint: buzz-acp + the chief of staff's resident Hermes gateway.
# Seeds nix, loads the agent Nostr identity, seeds a Hermes config (memory =
# tencentdb, model = OpenCode Go), writes the agent git identity, starts the
# gateway supervisor (the gateway also serves the Webapp on :9120), then execs
# buzz-acp, whose per-conversation `hermes acp` only attaches to that gateway.
# Kanban toolset + dispatcher OFF (Paperclip is the only durable work plane),
# lazy installs OFF and the Buzz platform OFF are not seeded here: they are
# managed scope, baked into the image as /etc/hermes/config.yaml
# (patches/buzz/managed-config.yaml).
set -eu

# ── config schema version ────────────────────────────────────────────────
# Two constants, deliberately NOT one. Conflating them is how the seeded value
# silently fell four schema versions behind upstream.
#
# OPC_CONFIG_VERSION is what we stamp on a config.yaml WE are writing now. It
# must equal upstream's DEFAULT_CONFIG["_config_version"], because the template
# below is maintained against the current schema. scripts/prepare.sh refuses to
# build when the two disagree, and the message names the ladder steps to read
# before bumping it — the review is the point: hermes's migrations rewrite this
# file in place, and one of them once removed agent.system_prompt from the
# front door's config while everything stayed green for 27 hours.
#
# OPC_CONFIG_VERSION_LEGACY is a FROZEN historical constant: the upstream
# default on 2026-08-17, when stamping was introduced. It is only ever applied
# to a pre-existing config.yaml that carries no version at all, so that such a
# file rejoins the ladder at the rung it was actually written for. Bumping it
# would assert that an old file is current and skip every migration it still
# needs. Do not touch it.
OPC_CONFIG_VERSION=57
OPC_CONFIG_VERSION_LEGACY=34

# Model/base-url/omp-provider seeding, shared with the hermes image so the two
# cannot disagree about what "the stack model" means.
. /usr/local/bin/opc-model-seed.sh

# Webapp sign-in (spec §3): the gateway gets a HASH, never the plaintext. The
# agent shares the gateway's uid and can read /proc/<gateway>/environ, so the
# plaintext is hashed here, first thing, and unset before any child process —
# opc-register-agent.sh, the gateway supervisor, buzz-acp — is started from this
# shell. hash_password is upstream's public helper; its salt is fresh on every
# boot, which (with no signing secret, on purpose) means a restart signs the
# phone out. Missing credentials only keep the Webapp off; Buzz is unaffected.
if [ -n "${HERMES_DASHBOARD_PASSWORD:-}" ]; then
    if _opc_hash="$(/opt/hermes-src/.venv/bin/python -c 'import os; from plugins.dashboard_auth.basic import hash_password; print(hash_password(os.environ["HERMES_DASHBOARD_PASSWORD"]))')" \
        && [ -n "$_opc_hash" ]; then
        export HERMES_DASHBOARD_BASIC_AUTH_PASSWORD_HASH="$_opc_hash"
        echo "[frontdoor] Webapp sign-in: password hashed for the gateway"
    else
        echo "[frontdoor] WARNING: could not hash HERMES_DASHBOARD_PASSWORD; Webapp sign-in stays off"
    fi
    unset _opc_hash
fi
unset HERMES_DASHBOARD_PASSWORD HERMES_DASHBOARD_BASIC_AUTH_PASSWORD
# Managed scope reads these as ${VAR}; an unset one stays a literal "${…}".
export HERMES_WEBAPP_PUBLIC_URL="${HERMES_WEBAPP_PUBLIC_URL:-}" \
       HERMES_DASHBOARD_BASIC_AUTH_USERNAME="${HERMES_DASHBOARD_BASIC_AUTH_USERNAME:-}" \
       HERMES_DASHBOARD_BASIC_AUTH_PASSWORD_HASH="${HERMES_DASHBOARD_BASIC_AUTH_PASSWORD_HASH:-}"

. /usr/local/bin/opc-nix-seed.sh
opc_nix_seed

# Repair an escaped .nix-profile in the agent's home before anything reads it.
# The ACP agent's HOME is $HERMES_HOME (/opt/data), which hermes-dashboard
# also serves as its managed-files root. A bare `nix profile add` (instead of
# the nix-add wrapper) leaves ~/.nix-profile resolving all the way into
# /nix/store, and the Files page builds its listing in a list comprehension
# with no per-entry guard (web_server.py:2562-2567), 403-ing any entry that
# resolves outside the root (:2425) — so ONE such symlink kills the whole
# directory listing. The wrapper avoids creating it; this makes the mistake
# survive only until the next restart instead of forever.
_np="${HERMES_HOME:-/opt/data}/.nix-profile"
if [ -L "$_np" ]; then
    _np_real="$(readlink -f "$_np" 2>/dev/null || true)"
    case "$_np_real" in
        "${HERMES_HOME:-/opt/data}"/*) : ;;
        *) echo "[frontdoor] removing escaped .nix-profile -> ${_np_real:-?} (breaks dashboard Files page)"
           rm -f "$_np" ;;
    esac
fi
unset _np _np_real

# The same check, wider, for every path this ROOT script writes below. The
# home is owned by uid 10000, i.e. by the agent, and a symlink it planted in the
# last run (`.agent.nsec -> /etc/hermes/config.yaml`, `.config/gh ->
# /usr/local/bin`) would otherwise have root write or chown the target to
# 10000 on this boot: managed scope gone (invariant 2), or root. No uid-10000
# process runs in this container yet, so removing the links now holds for the
# rest of the boot; the runtime writers (gitconfig writer, gateway supervisor,
# agent.log tee) run as uid 10000 and cannot be redirected to root's files.
# Links that stay inside the home are left alone (harmless: the agent owns
# both ends).
# >>> opc_scrub_home_links
opc_scrub_home_links() { # <home> <path relative to home>...  (a trailing /* = every entry of that dir)
    _sh_home="$1"; shift
    for _sh_rel in "$@"; do
        case "$_sh_rel" in
            */\*) _sh_dir="$_sh_home/${_sh_rel%/\*}"
                  [ -d "$_sh_dir" ] && [ ! -L "$_sh_dir" ] || continue
                  for _sh_p in "$_sh_dir"/* "$_sh_dir"/.[!.]* "$_sh_dir"/..?*; do
                      [ -L "$_sh_p" ] && opc_drop_escaping_link "$_sh_home" "$_sh_p"
                  done ;;
            *)    [ -L "$_sh_home/$_sh_rel" ] && opc_drop_escaping_link "$_sh_home" "$_sh_home/$_sh_rel" ;;
        esac
    done
    unset _sh_home _sh_rel _sh_dir _sh_p
    return 0
}
opc_drop_escaping_link() { # <home> <link>
    _dl_real="$(readlink -f "$2" 2>/dev/null || true)"
    case "$_dl_real" in
        "$1"/*) return 0 ;;
    esac
    echo "[frontdoor] WARNING: removing $2 -> ${_dl_real:-?} (a link out of the agent home; this root entrypoint writes there)"
    rm -f "$2"
    unset _dl_real
}
# <<< opc_scrub_home_links
# Parents before children: a removed parent link makes its children vanish.
opc_scrub_home_links "${HERMES_HOME:-/opt/data}" \
    buzz-relay-url .agent.nsec .paperclip-api.key .opc-control.key \
    config.yaml SOUL.md .opc-model-seed .opc-model-seed.lock \
    .opc .opc/git '.opc/git/*' \
    .config .config/gh '.config/gh/*' .config/git '.config/git/*' \
    .omp .omp/agent '.omp/agent/*' \
    .buzz-acp '.buzz-acp/*' plugins plugins/memory_tencentdb skills skills/paperclip-api \
    logs logs/agent.log logs/gateway-supervisor.log logs/gateway-supervisor.log.1

# Mise toolchains: node@lts + rust@stable + omp on the *-mise volume.
. /usr/local/bin/opc-mise-seed.sh
opc_mise_seed

. /usr/local/bin/opc-gh-seed.sh
opc_gh_seed

export BUZZ_PRIVATE_KEY="$(cat "${BUZZ_KEYS_DIR:-/keys}/agent.nsec")"
# ACP observer frames (the desktop's live agent transcript) are encrypted to
# the agent owner. The owner is the human who owns the agent (set via
# BUZZ_ACP_AGENT_OWNER in .env / compose, matching the relay's
# agent_owner_pubkey); fall back to the relay/owner key when unset. Without
# an owner, buzz-acp logs "relay observer requested but no agent owner was
# resolved" and never publishes frames — the desktop shows "No ACP activity
# yet" while the agent works (BUZZ_ACP_RELAY_OBSERVER=true is set in compose).
if [ -z "${BUZZ_ACP_AGENT_OWNER:-}" ] && [ -f "${BUZZ_KEYS_DIR:-/keys}/relay.pub" ]; then
    export BUZZ_ACP_AGENT_OWNER="$(cat "${BUZZ_KEYS_DIR:-/keys}/relay.pub")"
    echo "[frontdoor] ACP agent owner fallback: ${BUZZ_ACP_AGENT_OWNER}"
fi
# Bootstrap one-shots write /keys/paperclip-api.key (paperclip-bootstrap) and
# /keys/tencentdb-admin-user-id (tencentdb-bootstrap) after `docker compose
# down -v`. A container that boots before its one-shot finishes would run with
# empty PAPERCLIP_API_KEY — the paperclip skill then gets
# 403 "Board access required" on every call and looks like a dead integration.
# compose depends_on orders services; this bounded wait covers manual
# / --no-deps / recreated-container starts where the file may lag the process.
wait_for_keys() {
    missing=""
    for f in "$@"; do
        [ -s "$f" ] || missing="$missing $f"
    done
    [ -z "$missing" ] && return 0
    echo "[frontdoor] waiting for key file(s):$missing (bootstrap one-shot)…"
    n=0
    while [ "$n" -lt 90 ]; do
        n=$((n + 1))
        sleep 2
        missing=""
        for f in "$@"; do
            [ -s "$f" ] || missing="$missing $f"
        done
        [ -z "$missing" ] && { echo "[frontdoor] key files ready after $((n * 2))s"; return 0; }
    done
    echo "[frontdoor] WARNING: key files still missing after 180s:$missing — paperclip/memory integrations unavailable"
    return 1
}
wait_for_keys "${BUZZ_KEYS_DIR:-/keys}/paperclip-api.key" "${BUZZ_KEYS_DIR:-/keys}/tencentdb-admin-user-id"

# Paperclip board API key written by the paperclip-bootstrap one-shot: the
# keys volume is the single source of truth (no .env variable anymore).
if [ -f "${BUZZ_KEYS_DIR:-/keys}/paperclip-api.key" ]; then
    export PAPERCLIP_API_KEY="$(cat "${BUZZ_KEYS_DIR:-/keys}/paperclip-api.key")"
    echo "[frontdoor] PAPERCLIP_API_KEY loaded from keys volume"
fi
# TencentDB admin user_id written by the tencentdb-bootstrap one-shot: scopes
# the agent's memory writes (L0/L1) under the panel owner so the Memory Hub
# panel at 8125 can render them (the panel queries with asset.owner_user_id).
if [ -f "${BUZZ_KEYS_DIR:-/keys}/tencentdb-admin-user-id" ]; then
    export MEMORY_TENCENTDB_USER_ID="$(cat "${BUZZ_KEYS_DIR:-/keys}/tencentdb-admin-user-id")"
    echo "[frontdoor] MEMORY_TENCENTDB_USER_ID loaded from keys volume"
fi
: "${BUZZ_RELAY_URL:=ws://buzz:3000}"
# opc-hermes-acp.sh wrapper (installed as /usr/local/libexec/hermes): drops
# the spawned agent from root to the hermes runtime uid (10000) so the
# shared home stays single-owner; basename keeps buzz-acp's harness
# identity "hermes" (observer frames + HERMES_ACP_SKIP_CONFIGURED_MCP).
: "${BUZZ_ACP_AGENT_COMMAND:=/usr/local/libexec/hermes}"
: "${BUZZ_ACP_AGENT_ARGS:=acp}"
export BUZZ_RELAY_URL BUZZ_ACP_AGENT_COMMAND BUZZ_ACP_AGENT_ARGS
# Persist the resolved relay URL (the agent's terminal children get a sanitized
# env without it, and ad-hoc tooling reads the file).
mkdir -p /opt/data
printf '%s' "$BUZZ_RELAY_URL" > /opt/data/buzz-relay-url
echo "[frontdoor] relay=${BUZZ_RELAY_URL} agent=${BUZZ_ACP_AGENT_COMMAND} ${BUZZ_ACP_AGENT_ARGS}"

# The agent replies in channels by running the buzz CLI, but hermes scrubs
# BUZZ_PRIVATE_KEY/BUZZ_RELAY_URL from tool subprocess env (GHSA-rhgp-j443-
# p4rf: provider credentials never reach terminal/execute_code children), so
# the CLI can't authenticate. Wrap /usr/local/bin/buzz to inject the agent
# identity at runtime; terminal children (uid 10000) read the key copy in
# $HERMES_HOME/.agent.nsec (the /keys volume is read-only, so the entrypoint
# copies it there below).
if [ ! -f /usr/local/bin/buzz.bin ]; then
    mv /usr/local/bin/buzz /usr/local/bin/buzz.bin
fi
cat > /usr/local/bin/buzz <<EOF
#!/bin/sh
export BUZZ_PRIVATE_KEY="\${BUZZ_PRIVATE_KEY:-\$(cat "\${HERMES_HOME:-/opt/data}/.agent.nsec" 2>/dev/null)}"
export BUZZ_RELAY_URL="\${BUZZ_RELAY_URL:-$BUZZ_RELAY_URL}"
exec /usr/local/bin/buzz.bin "\$@"
EOF
chmod +x /usr/local/bin/buzz
echo "[frontdoor] buzz wrapper installed (agent identity for CLI)"

HH="${HERMES_HOME:-/opt/data}"

# The ACP agent runs with HOME=$HERMES_HOME (set in opc-hermes-acp.sh), so
# its omp config must live in the home: the nix seed writes /root/.omp
# (entrypoint HOME) which the agent cannot see. Seed provider + default role
# from the environment; the final whole-home chown below fixes ownership.
OMP_CONFIG_DIR="$HH/.omp"
opc_omp_seed
echo "[frontdoor] omp provider 'opc' → ${OPENAI_BASE_URL:-https://opencode.ai/zen/go/v1} model ${OPENAI_MODEL:-deepseek-v4.1-flash}"

# Runtime-uid key copy for the buzz wrapper: /keys is mounted read-only, so
# the agent's terminal children (uid 10000) cannot read the 600-root key
# file there. Drop a copy into the shared home, owned by the runtime uid.
if [ -f "${BUZZ_KEYS_DIR:-/keys}/agent.nsec" ]; then
    mkdir -p "$HH"
    cp "${BUZZ_KEYS_DIR:-/keys}/agent.nsec" "$HH/.agent.nsec"
    chown "${HERMES_UID:-10000}:${HERMES_GID:-10000}" "$HH/.agent.nsec" 2>/dev/null || true
    chmod 600 "$HH/.agent.nsec"
    echo "[frontdoor] agent key copied to $HH/.agent.nsec for runtime uid"
fi

# Agent git identity for the resident gateway (spec §2). Turns run inside the
# gateway, which buzz-acp does not start, so buzz-acp's GIT_CONFIG_* env never
# reaches them; the same entries (crates/buzz-acp/src/git.rs, agent mode) go
# into a 0600 file in the home instead. It [include]s the gh config that
# opc_gh_seed wrote above (GIT_CONFIG_GLOBAL), so GitHub credentials stay.
# A failure costs signed commits and relay git auth, not the boot.
# The writer drops to uid 10000 itself (it writes into the agent's tree, see
# the link scrub above), so the home must already be writable by that uid on a
# fresh volume; the whole-home chown further down comes too late for it.
chown -h "${HERMES_UID:-10000}:${HERMES_GID:-10000}" "$HH" 2>/dev/null || true
OPC_AGENT_GIT_CONFIG_GLOBAL=""
if _opc_git="$(/usr/local/bin/opc-agent-gitconfig.sh "$HH" "$BUZZ_RELAY_URL")"; then
    OPC_AGENT_GIT_CONFIG_GLOBAL="$(printf '%s\n' "$_opc_git" | sed -n 's/^GIT_CONFIG_GLOBAL=//p')"
    echo "[frontdoor] agent git identity written to $OPC_AGENT_GIT_CONFIG_GLOBAL"
else
    echo "[frontdoor] WARNING: agent git identity not written; the gateway uses the gh config only"
fi
unset _opc_git

# Same problem, same fix, for the board key. The issue watcher runs as the
# agent uid and needs Paperclip access; when it is spawned by the agent it
# inherits PAPERCLIP_API_KEY, but a watcher started any other way falls back to
# /keys/paperclip-api.key — which is 600-root and unreadable, so it silently
# polls forever logging "paperclip down?".
if [ -f "${BUZZ_KEYS_DIR:-/keys}/paperclip-api.key" ]; then
    mkdir -p "$HH"
    cp "${BUZZ_KEYS_DIR:-/keys}/paperclip-api.key" "$HH/.paperclip-api.key"
    chown "${HERMES_UID:-10000}:${HERMES_GID:-10000}" "$HH/.paperclip-api.key" 2>/dev/null || true
    chmod 600 "$HH/.paperclip-api.key"
    echo "[frontdoor] board key copied to $HH/.paperclip-api.key for runtime uid"
fi

# OPC control key: read-API calls to event-bridge (policy, control state,
# events). Mirrored for the same reason as the board key — the agent runs as
# uid 10000 and /keys is 600-root. Mutations additionally need an owner-signed
# Buzz command, so this file alone cannot pause or stop anything.
if [ -f "${BUZZ_KEYS_DIR:-/keys}/opc-control.key" ]; then
    mkdir -p "$HH"
    cp "${BUZZ_KEYS_DIR:-/keys}/opc-control.key" "$HH/.opc-control.key"
    chown "${HERMES_UID:-10000}:${HERMES_GID:-10000}" "$HH/.opc-control.key" 2>/dev/null || true
    chmod 600 "$HH/.opc-control.key"
    export OPC_API_KEY="$(cat "$HH/.opc-control.key")"
    echo "[frontdoor] control key copied to $HH/.opc-control.key for runtime uid"
fi
: "${OPC_API_URL:=http://event-bridge:8645}"
export OPC_API_URL

# Deterministic loop breaker seed: every agent identity except the relay, the
# front door itself, and the system-event author. buzz-acp drops untagged chat
# from these pubkeys (the NIP-OA sibling test does not identify them — only the
# front door carries an attestation), so two agents cannot answer each other
# forever. Names come from the keys volume, so a new expert is covered with no
# second place to edit.
if [ -z "${BUZZ_ACP_AGENT_AUTHORS:-}" ]; then
    _authors=""
    for _pub in "${BUZZ_KEYS_DIR:-/keys}"/*.pub; do
        [ -s "$_pub" ] || continue
        case "$(basename "$_pub")" in
            relay.pub|agent.pub|paperclip.pub) continue ;;
        esac
        _val="$(cat "$_pub")"
        _authors="${_authors:+$_authors,}$_val"
    done
    export BUZZ_ACP_AGENT_AUTHORS="$_authors"
    unset _authors _pub _val
fi
: "${BUZZ_ACP_OPC_EVENT_TAG:=opc-event}"
: "${BUZZ_ACP_OPC_EVENT_AUTHORS:=}"
if [ -z "${BUZZ_ACP_OPC_EVENT_AUTHORS}" ] && [ -s "${BUZZ_KEYS_DIR:-/keys}/paperclip.pub" ]; then
    export BUZZ_ACP_OPC_EVENT_AUTHORS="$(cat "${BUZZ_KEYS_DIR:-/keys}/paperclip.pub")"
fi
: "${BUZZ_ACP_OPC_SEEN_FILE:=$HH/.buzz-acp/opc-events.seen}"
mkdir -p "$HH/.buzz-acp"
export BUZZ_ACP_OPC_EVENT_TAG BUZZ_ACP_OPC_EVENT_AUTHORS BUZZ_ACP_OPC_SEEN_FILE
echo "[frontdoor] agent-author gate seeded (${BUZZ_ACP_AGENT_AUTHORS:-none}); system event author=${BUZZ_ACP_OPC_EVENT_AUTHORS:-none}"

# TencentDB Knowledge Plane (PRD v10.1): sync the memory_tencentdb Hermes
# MemoryProvider into $HERMES_HOME/plugins/ (user-plugin discovery path) on
# every boot — image updates propagate into existing volumes.
MP_SRC="/opt/hermes/memory_tencentdb"
MP_DST="$HH/plugins/memory_tencentdb"
if [ -d "$MP_SRC" ]; then
    mkdir -p "$HH/plugins"
    rm -rf "$MP_DST"
    cp -r "$MP_SRC" "$MP_DST"
    echo "[frontdoor] synced memory provider: memory_tencentdb"
fi

# Single definition of the front door prompt: the seed below and the
# migration further down both read it, so they cannot disagree.
OPC_FRONTDOOR_PROMPT="You are a conversational chat assistant in the Buzz workspace. Reply directly and concisely, in the user's language. IMPORTANT: post every reply to the channel with the Buzz CLI: buzz messages send --reply-to EVENT_ID --content 'TEXT' (the event_id to anchor to is given in the context; omit --reply-to only for channel-root/broadcast posts). Do NOT explore the environment, read files, or run other tools unless the user explicitly asks you to."
if [ ! -f "$HH/config.yaml" ]; then
    mkdir -p "$HH"
    # Written aside and renamed into place: the dashboard (same home) waits for
    # config.yaml to appear and then runs upstream's stage2 config migration on
    # it. A `cat >` straight into config.yaml exists, empty, before its content
    # lands; the dashboard caught that window on a clean install, read schema
    # 0, "migrated" it to a bare _config_version file and erased this seed.
    # A seed interrupted by a crash leaves its temp file behind; nothing reads it, clear it.
    rm -f "$HH"/.config.yaml.opc-seed.*
    _opc_seed="$HH/.config.yaml.opc-seed.$$"
    cat > "$_opc_seed" <<YAML
_config_version: ${OPC_CONFIG_VERSION}
agent:
  # Conversational default: answer directly; do NOT explore the environment
  # or run other tools unless the user explicitly asks. Reply text alone is
  # never delivered to Buzz — the agent MUST post its answer via the Buzz CLI
  # (buzz messages send --reply-to EVENT_ID; the harness supplies the
  # event_id to anchor to).
  #
  # The "do not implement, delegate" rule is NOT here — it lives in SOUL.md
  # (synced above). This key is resolved by `class HermesCLI` in cli.py, so it
  # only applies to `hermes chat`; the ACP lane this front door runs never
  # reads it. Keep this prompt to what it is for: conversational tone and the
  # Buzz posting mechanic.
  system_prompt: "${OPC_FRONTDOOR_PROMPT}"
memory:
  provider: memory_tencentdb
model:
  provider: custom
  api_key: \${OPENAI_API_KEY}
  base_url: $(opc_yaml_quote "${OPENAI_BASE_URL:-https://opencode.ai/zen/go/v1}")
  default: $(opc_yaml_quote "${OPENAI_MODEL:-deepseek-v4.1-flash}")
YAML
    mv -f "$_opc_seed" "$HH/config.yaml"
    unset _opc_seed
    echo "[frontdoor] seeded $HH/config.yaml (memory=tencentdb; model=${OPENAI_MODEL:-deepseek-v4.1-flash})"
fi

# Follow .env on the model lines we seeded (see opc-model-seed.sh: a field is
# moved only while it still holds the value OPC last wrote, so a model picked
# in the dashboard or with /model is never reverted).
opc_model_follow "$HH/config.yaml" default "${OPENAI_MODEL:-deepseek-v4.1-flash}" "$OPC_STACK_MODEL_DEFAULTS"
opc_model_follow "$HH/config.yaml" base_url "${OPENAI_BASE_URL:-https://opencode.ai/zen/go/v1}" "$OPC_STACK_BASE_URL_DEFAULTS"
if [ -f "$HH/config.yaml" ]; then
    # Existing editable configs may predate the explicit custom-provider key
    # route. Insert only when the model block has no api_key; operator-set
    # credentials are left untouched.
    python3 - "$HH/config.yaml" <<'PYEOF'
import re
import sys

path = sys.argv[1]
with open(path, encoding="utf-8") as handle:
    lines = handle.readlines()
start = next((i for i, line in enumerate(lines) if re.match(r"^model:\s*$", line)), None)
if start is None:
    raise SystemExit(0)
end = next(
    (i for i in range(start + 1, len(lines)) if lines[i].strip() and not lines[i].startswith((" ", "\t"))),
    len(lines),
)
block = lines[start:end]
if any(re.match(r"^  api_key\s*:", line) for line in block):
    raise SystemExit(0)
if not any(re.match(r"^  provider:\s*custom\s*$", line.rstrip("\n")) for line in block):
    raise SystemExit(0)
provider = next(i for i in range(start + 1, end) if re.match(r"^  provider:\s*custom\s*$", lines[i].rstrip("\n")))
lines.insert(provider + 1, "  api_key: ${OPENAI_API_KEY}\n")
with open(path, "w", encoding="utf-8") as handle:
    handle.writelines(lines)
print("[frontdoor] added model.api_key env reference to existing config")
PYEOF
    # Pre-s12 configs (no _config_version) trip hermes's "predates version
    # 12" migration refusal on every boot; stamp the current version once.
    if ! grep -q "^_config_version:" "$HH/config.yaml"; then
        sed -i "1i _config_version: $OPC_CONFIG_VERSION_LEGACY" "$HH/config.yaml"
        echo "[frontdoor] stamped _config_version: $OPC_CONFIG_VERSION_LEGACY onto existing $HH/config.yaml"
    fi
fi

# system_prompt reconciliation. Two things make "seed it once" insufficient:
# config.yaml is only written when ABSENT, and hermes runs its own config
# migrations on it (this volume arrived at _config_version 37 with the
# system_prompt gone entirely — the front door had been running with NO
# prompt at all, which is exactly why it built a prototype itself instead of
# filing a ticket). So reconcile on every boot: append the delegation clause
# to an existing prompt, or write the whole prompt if there is none.
if [ -f "$HH/config.yaml" ] && ! grep -q "conversational chat assistant" "$HH/config.yaml"; then
    FD_PROMPT="$OPC_FRONTDOOR_PROMPT" python3 - "$HH/config.yaml" <<'PYEOF'
import os, re, sys
path = sys.argv[1]
src = open(path, encoding="utf-8").read()
line = '  system_prompt: "' + os.environ["FD_PROMPT"].replace('"', '\\"') + '"\n'
if re.search(r'^  system_prompt:', src, re.M):
    src = re.sub(r'^  system_prompt: ".*?"$', line.rstrip("\n"), src, count=1, flags=re.M | re.S)
else:
    src = re.sub(r'^(agent:\n(?:  [^\n]*\n|    [^\n]*\n)*)',
                 lambda m: m.group(1) + line, src, count=1, flags=re.M)
open(path, "w", encoding="utf-8").write(src)
print("[frontdoor] restored the conversational system_prompt")
PYEOF
fi

: "${OPENAI_API_KEY:=}"
: "${OPENAI_BASE_URL:=https://opencode.ai/zen/go/v1}"
export OPENAI_API_KEY OPENAI_BASE_URL

# Self-healing agent registration (profile + channel membership) — runs
# alongside buzz-acp so a fresh deploy needs no manual setup steps.
opc-register-agent.sh &


# Agent identity: sync SOUL.md from the image on every boot.
#
# This is where the "you are not the implementer" rule lives, and it has to be
# here rather than in config.yaml's agent.system_prompt: that key is resolved
# by `class HermesCLI` in cli.py, so it applies to `hermes chat` and NOT to
# `hermes acp` — the lane this front door actually runs. AIAgent builds SOUL.md
# into its own prompt (agent/system_prompt.py -> load_soul_md, scoped to the
# agent's own home), so SOUL.md holds in every lane.
#
# Overwritten every boot on purpose: the image is the source of truth, the same
# way skills are. config.yaml is NOT a safe place for a rule that must hold —
# hermes migrates that file and this volume arrived at _config_version 37 with
# its seeded system_prompt silently gone.
if [ -f /opt/hermes/SOUL.md ]; then
    mkdir -p "$HH"
    cp /opt/hermes/SOUL.md "$HH/SOUL.md"
    echo "[frontdoor] synced SOUL.md (agent identity + delegation rule)"
fi

# paperclip-api skill (GitHub integration): sync from image on every boot —
# image updates propagate into existing volumes.
SK_SRC="/opt/hermes/skills/paperclip-api"
SK_DST="$HH/skills/paperclip-api"
if [ -d "$SK_SRC" ]; then
    mkdir -p "$HH/skills"
    rm -rf "$SK_DST"
    cp -r "$SK_SRC" "$SK_DST"
    echo "[frontdoor] synced skill: paperclip-api"
fi

# Single-owner shared home: every hermes process touching this volume runs
# as uid 10000 (the ACP agent via the setpriv wrapper, and hermes-dashboard).
# All root entrypoint seeds above land before this line; any root-owned
# leftovers from earlier boots (state.db, -wal/-shm, sessions/, cache/) are
# read-only for uid 10000 — SQLite WAL cannot be shared across two unix
# users, so a root-owned state.db trips hermes's writability preflight and
# spams "TUI session store unavailable" while the dashboard loses its
# Sessions/Chat features. Root-created artifacts written after this line
# (issue-watcher sweep.log) are harmless diagnostics.
mkdir -p "$HH/logs"
chown -R "${HERMES_UID:-10000}:${HERMES_GID:-10000}" "$HH" 2>/dev/null || true

# The chief of staff's resident gateway (spec §2): the only process that starts
# it is this supervisor (see opc-gateway-supervisor.sh for the exit contract
# and the environment it hands the gateway). setsid gives it its own session
# and process group, apart from buzz-acp's pipeline; buzz-acp stays the
# container's main process, so a parked (exit 78) gateway never stops Buzz.
# The supervisor drops to uid 10000 (+ nixagents) itself before it opens its log.
OPC_AGENT_GIT_CONFIG_GLOBAL="$OPC_AGENT_GIT_CONFIG_GLOBAL" \
    setsid /usr/local/bin/opc-gateway-supervisor.sh </dev/null &
echo "[frontdoor] gateway supervisor started (log: $HH/logs/gateway-supervisor.log)"

# Mirror buzz-acp's own logs (Rust tracing, incl. `acp::thought` reasoning
# enabled via RUST_LOG) AND the ACP agent's python stderr logs into the shared
# hermes home's agent.log, so the hermes dashboard Logs page
# (/api/logs?file=agent) shows live agent activity. stdbuf -oL keeps the file
# line-buffered. Note: this makes buzz-acp a pipeline member instead of PID 1 —
# `docker compose stop` may hard-kill it; sessions persist per-turn in
# state.db, so no data is lost. The tee runs as uid 10000: it opens a file in
# the agent's tree, and as root it would append (forever, every line) to
# whatever logs/agent.log points at.
exec /usr/local/bin/buzz-acp "$@" 2>&1 | setpriv --reuid="${HERMES_UID:-10000}" --regid="${HERMES_GID:-10000}" \
    --clear-groups stdbuf -oL tee -a "$HH/logs/agent.log"
