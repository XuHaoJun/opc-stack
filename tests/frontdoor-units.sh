#!/bin/sh
# Offline unit gates for the frontdoor image. No stack, no network, no real keys.
#
#   OPC_IMAGE=opcv1/frontdoor:local tests/frontdoor-units.sh
#
# What it pins (spec docs/superpowers/specs/2026-12-10-hermes-v1-upgrade-design.md §2/§3):
#   1. opc-agent-gitconfig.sh writes the agent git identity that buzz-acp's git.rs
#      used to inject as GIT_CONFIG_* env. Compared against
#      tests/fixtures/frontdoor-agent-git-golden.json (placeholders substituted,
#      `compare_presence_only` keys checked for presence). The existing global
#      (gh credentials) stays visible through an [include] that comes FIRST.
#   2. opc-gateway-supervisor.sh honours the --external-supervisor exit contract:
#      0 → back off, 75 → rerun at once, 78 → stop for good.
#   3. The gateway's environment carries no Buzz key, no dashboard password, no
#      attach-only flag, no git env config, and does carry the static agent env.
#   4. The hermes wrapper sets attach-only for `acp` only, and keeps the agent git
#      config for the gateway.
#   5. Image contents: managed scope, Webapp bundle, git helper links, guards module.
#   6. The resident gateway's Webapp: signed-in with credentials, off (and the
#      gateway still up) without them; no api_server even when the home's .env
#      carries a usable API_SERVER_KEY (hermes-dashboard's stage2-hook writes one).
#      A home config.yaml naming dashboard.basic_auth cannot turn the Webapp on
#      without .env credentials (managed scope pins basic_auth to the env).
#   7. The config.yaml seed is renamed into place, never visible half-written to the
#      dashboard (which migrates whatever config.yaml it first sees).
set -eu
cd "$(dirname "$0")/.."

IMG="${OPC_IMAGE:-${IMAGE_PREFIX:-opc}/frontdoor:local}"
GOLDEN=tests/fixtures/frontdoor-agent-git-golden.json

fail() { echo "FAIL  $1"; exit 1; }
pass() { echo "ok    $1"; }

docker image inspect "$IMG" >/dev/null 2>&1 || fail "image $IMG not found (build it first)"

T="$(mktemp -d)"
chmod 0777 "$T"
cleanup() {
  # Files are created by root / uid 10000 inside the container; remove them there.
  docker run --rm --network none -v "$T:/t" --entrypoint sh "$IMG" -c 'rm -rf /t/* /t/.[!.]* 2>/dev/null; true' >/dev/null 2>&1 || true
  rmdir "$T" 2>/dev/null || true
}
trap cleanup EXIT INT TERM

# in_image <script> [docker run args...]: run a sh script in the image, offline, /t = $T.
in_image() {
  _script="$1"; shift
  docker run --rm --network none -v "$T:/t" "$@" --entrypoint sh "$IMG" -c "$_script"
}

# ── test identity: generated here, never a real key ─────────────────────────
KEYOUT="$(in_image '/usr/local/bin/buzz-admin generate-key')"
PUB="$(printf '%s\n' "$KEYOUT" | sed -n 's/^Public key:  //p')"
SEC="$(printf '%s\n' "$KEYOUT" | sed -n 's/^Secret key:  //p')"
[ "${#PUB}" = 64 ] && [ "${#SEC}" = 64 ] || fail "could not generate a test key: $KEYOUT"

# ── 1. agent git config matches the golden ───────────────────────────────────
# check_gitconfig <case> <relay-url> <expected RELAY> <expected HOST>
check_gitconfig() {
  _case="$1" _relay="$2" _want_relay="$3" _want_host="$4"
  in_image "
    set -e
    mkdir -p /t/home
    printf '%s' '$SEC' > /t/home/.agent.nsec
    chmod 600 /t/home/.agent.nsec
    # As in the frontdoor: the home and the key copy belong to the runtime uid.
    chown 10000:10000 /t/home /t/home/.agent.nsec
    rm -f /t/global
    git config --file /t/global url.https://github.com/.insteadOf git@github.com:
    GIT_CONFIG_GLOBAL=/t/global /usr/local/bin/opc-agent-gitconfig.sh /t/home '$_relay' > /t/$_case.out
    git config --file /t/home/.opc/git/config --list > /t/$_case.list
    stat -c '%a %u' /t/home/.opc/git /t/home/.opc/git/config /t/home/.opc/git/.nostr-key > /t/$_case.stat
    cat /t/home/.opc/git/.nostr-key > /t/$_case.key
    GIT_CONFIG_GLOBAL=/t/home/.opc/git/config git config --global --includes --get url.https://github.com/.insteadof > /t/$_case.incl || true
  " || fail "$_case: opc-agent-gitconfig.sh failed"

  [ "$(cat "$T/$_case.out")" = "GIT_CONFIG_GLOBAL=/t/home/.opc/git/config" ] \
    || fail "$_case: unexpected stdout: $(cat "$T/$_case.out")"
  [ "$(cat "$T/$_case.stat")" = "$(printf '700 10000\n600 10000\n600 10000')" ] \
    || fail "$_case: permissions/owner wrong: $(cat "$T/$_case.stat" | tr '\n' ' ')"
  [ "$(cat "$T/$_case.key")" = "$SEC" ] || fail "$_case: keyfile is not the hex secret (no newline)"
  [ "$(cat "$T/$_case.incl")" = "git@github.com:" ] \
    || fail "$_case: entry from the included global is not visible through the agent config"

  python3 tests/fixtures/compare-agent-git-golden.py "$GOLDEN" "$T/$_case.list" /t/global \
    "$PUB" "$_want_relay" "$_want_host" /t/home/.opc/git \
    || fail "$_case: git config differs from the golden"
  pass "$_case: agent git config equals the golden (include first, 0700/0600, uid 10000)"
}
check_gitconfig tailnet "wss://relay.example.ts.net/" "https://relay.example.ts.net" "relay.example.ts.net"
# Second run on the same home: idempotent rewrite, localhost host → "buzz" (git.rs identity_entries).
check_gitconfig localhost "ws://localhost:3000" "http://localhost:3000" "buzz"

# Agent-planted symlinks: the home is uid 10000's, the writer is started by root.
# `.opc/git` (then `.opc`) pointing at a root-owned directory must not get that
# directory chmod/chowned/written: the writer replaces the link with a real dir.
# check_symlink <case> <link path under /t/home>
check_symlink() {
  _case="$1" _link="$2"
  in_image "
    set -e
    rm -rf /t/rootdir-$_case && mkdir /t/rootdir-$_case && chmod 0755 /t/rootdir-$_case
    printf keep > /t/rootdir-$_case/f && chmod 0644 /t/rootdir-$_case/f
    rm -rf /t/home/.opc
    [ $_link = .opc ] || { mkdir -p /t/home/.opc && chown 10000:10000 /t/home/.opc; }
    ln -s /t/rootdir-$_case /t/home/$_link && chown -h 10000:10000 /t/home/$_link
    /usr/local/bin/opc-agent-gitconfig.sh /t/home ws://localhost:3000 > /t/$_case.out 2> /t/$_case.err
    stat -c '%a %u %g' /t/rootdir-$_case /t/rootdir-$_case/f > /t/$_case.stat
    ls -A /t/rootdir-$_case > /t/$_case.ls
    { [ -L /t/home/$_link ] && echo link || echo notlink; } > /t/$_case.kind
    stat -c '%a %u' /t/home/.opc/git /t/home/.opc/git/config >> /t/$_case.kind
  " || fail "$_case: writer failed with a symlinked $_link: $(cat "$T/$_case.err" 2>/dev/null)"
  [ "$(cat "$T/$_case.stat")" = "$(printf '755 0 0\n644 0 0')" ] \
    || fail "$_case: root-owned link target changed: $(tr '\n' ' ' < "$T/$_case.stat")"
  [ "$(cat "$T/$_case.ls")" = f ] || fail "$_case: writer wrote into the link target: $(tr '\n' ' ' < "$T/$_case.ls")"
  [ "$(cat "$T/$_case.kind")" = "$(printf 'notlink\n700 10000\n600 10000')" ] \
    || fail "$_case: $_link not replaced by a real 0700 uid-10000 dir: $(tr '\n' ' ' < "$T/$_case.kind")"
  grep -q "replacing symlink" "$T/$_case.err" || fail "$_case: the replaced symlink was not reported"
  pass "$_case: symlinked $_link -> root dir: target untouched, replaced by a real dir (writer runs as uid 10000)"
}
check_symlink symlink-git .opc/git
check_symlink symlink-opc .opc

# ── 2 + 3. supervisor exit contract and gateway environment ──────────────────
mkdir -p "$T/sup"
chmod 0777 "$T/sup"
cat > "$T/fake-hermes" <<'SH'
#!/bin/sh
n=$(( $(cat /t/sup/count 2>/dev/null || echo 0) + 1 ))
echo "$n" > /t/sup/count
date +%s%N > /t/sup/time.$n
echo "uid=$(id -u) groups=$(id -G)" > /t/sup/id.$n
env > /t/sup/env.$n
echo "$*" > /t/sup/args.$n
echo "fake gateway run $n"
case "$n" in 1) exit 0 ;; 2) exit 75 ;; 3) exit 78 ;; *) exit 0 ;; esac
SH
chmod 0755 "$T/fake-hermes"
timeout 90 docker run --rm --network none -v "$T:/t" \
  -v "$T/fake-hermes:/usr/local/libexec/hermes:ro" \
  -e HERMES_HOME=/t/home \
  -e OPC_GATEWAY_LOG=/t/sup/gateway-supervisor.log \
  -e OPC_AGENT_GIT_CONFIG_GLOBAL=/t/home/.opc/git/config \
  -e BUZZ_PRIVATE_KEY=deadbeef -e BUZZ_RELAY_URL=ws://buzz:3000 -e NOSTR_PRIVATE_KEY=deadbeef \
  -e HERMES_DASHBOARD_BASIC_AUTH_PASSWORD=plaintext -e HERMES_DASHBOARD_PASSWORD=plaintext \
  -e OPC_HERMES_GATEWAY_ATTACH_ONLY=1 \
  -e GIT_CONFIG_PARAMETERS="'user.name=x'" -e GIT_CONFIG_COUNT=1 -e GIT_CONFIG_KEY_0=user.name -e GIT_CONFIG_VALUE_0=x \
  -e GIT_CONFIG_GLOBAL=/t/global \
  --entrypoint /usr/local/bin/opc-gateway-supervisor.sh "$IMG" >"$T/sup/stdout" 2>&1 \
  || fail "supervisor did not stop on its own after exit 78 (rc $?): $(tail -5 "$T/sup/stdout")"
[ "$(cat "$T/sup/count" 2>/dev/null)" = 3 ] || fail "supervisor ran the gateway $(cat "$T/sup/count" 2>/dev/null || echo 0) times, want 3"
grep -q "FATAL exit 78" "$T/sup/gateway-supervisor.log" || fail "log has no 'FATAL exit 78'"
grep -q "fake gateway run 2" "$T/sup/gateway-supervisor.log" || fail "gateway output is not in the supervisor log"
python3 - "$T/sup" <<'PY' || fail "supervisor timing: exit 0 must back off, exit 75 must rerun at once"
import sys
d = sys.argv[1]
t = [int(open(f"{d}/time.{i}").read()) / 1e9 for i in (1, 2, 3)]
if t[1] - t[0] < 0.9:
    sys.exit(f"exit 0 → rerun after {t[1]-t[0]:.2f}s, want >= 1s backoff")
if t[2] - t[1] > 0.9:
    sys.exit(f"exit 75 → rerun after {t[2]-t[1]:.2f}s, want immediate")
PY
pass "supervisor: 0 backs off, 75 reruns at once, 78 stops (3 runs, FATAL logged)"
grep -q "^uid=10000 groups=.*\b3000\b" "$T/sup/id.1" || fail "supervisor/gateway not uid 10000 + nixagents: $(cat "$T/sup/id.1")"
pass "supervisor started as root runs (and starts the gateway) as uid 10000 + gid 3000"

# The log is in the agent's home: a symlink there must not lead the supervisor to a root file.
mkdir -p "$T/sup2" && chmod 0777 "$T/sup2"
printf '#!/bin/sh\nexit 78\n' > "$T/fake-hermes-78" && chmod 0755 "$T/fake-hermes-78"
in_image 'printf keep > /t/sup2/rootfile && chmod 0644 /t/sup2/rootfile && ln -s /t/sup2/rootfile /t/sup2/gateway-supervisor.log' \
  || fail "could not stage the supervisor log symlink"
timeout 20 docker run --rm --network none -v "$T:/t" -v "$T/fake-hermes-78:/usr/local/libexec/hermes:ro" \
  -e HERMES_HOME=/t/home -e OPC_GATEWAY_LOG=/t/sup2/gateway-supervisor.log \
  --entrypoint /usr/local/bin/opc-gateway-supervisor.sh "$IMG" >"$T/sup2/stdout" 2>&1 || true
r="$(in_image 'stat -c "%a %u" /t/sup2/rootfile; cat /t/sup2/rootfile')"
[ "$r" = "$(printf '644 0\nkeep')" ] || fail "supervisor wrote through a symlinked log into a root-owned file: $(printf '%s' "$r" | tr '\n' ' ')"
pass "supervisor log symlinked to a root-owned file: file untouched"

[ "$(cat "$T/sup/args.1")" = "gateway run --external-supervisor" ] || fail "gateway argv: $(cat "$T/sup/args.1")"
E="$T/sup/env.1"
for v in BUZZ_PRIVATE_KEY BUZZ_RELAY_URL NOSTR_PRIVATE_KEY HERMES_DASHBOARD_BASIC_AUTH_PASSWORD \
         HERMES_DASHBOARD_PASSWORD OPC_HERMES_GATEWAY_ATTACH_ONLY GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT \
         GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0 OPC_AGENT_GIT_CONFIG_GLOBAL; do
  grep -q "^$v=" "$E" && fail "gateway env still carries $v"
done
for kv in BUZZ_OUTPUT_FORMAT=agent HERMES_ACP_SKIP_CONFIGURED_MCP=1 GIT_TERMINAL_PROMPT=0 \
          BUZZ_GIT_IDENTITY=agent HERMES_DISABLE_LAZY_INSTALLS=1 \
          GIT_CONFIG_GLOBAL=/t/home/.opc/git/config; do
  grep -qx "$kv" "$E" || fail "gateway env lacks $kv"
done
# Managed scope expands ${VAR}; an UNSET var stays literal (and a literal public_url
# turns the Webapp off), so the supervisor must define them, empty if need be.
for v in HERMES_WEBAPP_PUBLIC_URL HERMES_DASHBOARD_BASIC_AUTH_USERNAME HERMES_DASHBOARD_BASIC_AUTH_PASSWORD_HASH; do
  grep -q "^$v=" "$E" || fail "gateway env does not define $v (managed-scope \${$v} would stay literal)"
done
grep -q '^PATH=/usr/local/libexec/opc-git:' "$E" || fail "gateway PATH does not start with the git helper dir"
pass "gateway env: no keys/password/attach-only/git env config; static agent env + agent GIT_CONFIG_GLOBAL"

# ── 4. wrapper: attach-only for acp only; agent git config kept ──────────────
cat > "$T/fake-venv-hermes" <<'SH'
#!/bin/sh
{ echo "uid=$(id -u) groups=$(id -G)"; env; } > "/t/wrap.$1"
SH
chmod 0755 "$T/fake-venv-hermes"
in_image '
  set -e
  mkdir -p /t/home/.opc/git
  HERMES_HOME=/t/home /usr/local/libexec/hermes acp
  HERMES_HOME=/t/home OPC_HERMES_GATEWAY_ATTACH_ONLY= GIT_CONFIG_GLOBAL=/t/home/.opc/git/config /usr/local/libexec/hermes gateway run
' -v "$T/fake-venv-hermes:/opt/hermes-src/.venv/bin/hermes:ro" || fail "wrapper run failed"
grep -qx "OPC_HERMES_GATEWAY_ATTACH_ONLY=1" "$T/wrap.acp" || fail "wrapper: acp is not attach-only"
grep -q "^OPC_HERMES_GATEWAY_ATTACH_ONLY=1" "$T/wrap.gateway" && fail "wrapper: gateway run got attach-only"
grep -qx "GIT_CONFIG_GLOBAL=/t/home/.opc/git/config" "$T/wrap.gateway" || fail "wrapper: gateway lost the agent git config"
grep -q "^uid=10000 groups=.*\b3000\b" "$T/wrap.gateway" || fail "wrapper: not uid 10000 + nixagents: $(head -1 "$T/wrap.gateway")"
pass "wrapper: attach-only only for acp; gateway keeps agent git config, uid 10000 + gid 3000"

# ── 5. image contents ─────────────────────────────────────────────────────────
in_image '
  set -e
  [ "$(stat -c "%a %U" /etc/hermes/config.yaml)" = "444 root" ] || { echo "managed scope not 0444 root"; exit 1; }
  grep -q "port: 9120" /etc/hermes/config.yaml || { echo "no webapp block"; exit 1; }
  [ -n "${HERMES_WEBAPP_DIST:-}" ] && [ -f "$HERMES_WEBAPP_DIST/index.html" ] || { echo "no webapp bundle at ${HERMES_WEBAPP_DIST:-unset}"; exit 1; }
  for h in git-credential-nostr git-sign-nostr; do
    [ "$(readlink /usr/local/libexec/opc-git/$h)" = /usr/local/bin/buzz-acp ] || { echo "$h link wrong"; exit 1; }
  done
  [ -z "${OPC_HERMES_SHARED_NATIVE:-}" ] || { echo "OPC_HERMES_SHARED_NATIVE still set"; exit 1; }
  [ -f /tmp/hermes-acp-memory-ingress.patch ] && [ -f /tmp/hermes-opc-gateway-guards.patch ] || { echo "patches not left in /tmp for the hermes image"; exit 1; }
  /opt/hermes-src/.venv/bin/python -c "import hermes_cli.opc_guards, gateway.opc_memory_stamp"
  h="$(HERMES_DASHBOARD_PASSWORD=pw /opt/hermes-src/.venv/bin/python -c "import os; from plugins.dashboard_auth.basic import hash_password; print(hash_password(os.environ[\"HERMES_DASHBOARD_PASSWORD\"]))")"
  /opt/hermes-src/.venv/bin/python -c "import sys; from plugins.dashboard_auth.basic import validate_password_hash; sys.exit(0 if validate_password_hash(sys.argv[1]) else 1)" "$h"
' || fail "image contents"
pass "image: managed scope 0444, Webapp bundle, git helper links, guards + stamp modules, hash_password"

# The entrypoint drops the plaintext before anything is started from it.
EP=patches/buzz/frontdoor-entrypoint.sh
unset_line="$(grep -n '^unset HERMES_DASHBOARD_PASSWORD' "$EP" | head -1 | cut -d: -f1)"
first_bg="$(grep -n '&$\|setsid' "$EP" | head -1 | cut -d: -f1)"
[ -n "$unset_line" ] && [ -n "$first_bg" ] && [ "$unset_line" -lt "$first_bg" ] \
  || fail "entrypoint must unset HERMES_DASHBOARD_PASSWORD before starting any background process"
pass "entrypoint unsets the plaintext dashboard password before any child starts"

# ── 6. resident gateway: Webapp with and without credentials (real gateway) ──
cat > "$T/gw.sh" <<'SH'
set -u
mode="$1"
home="/t/gw-$mode"
mkdir -p "$home" && chown 10000:10000 "$home"
# What hermes-dashboard's stage2-hook leaves in the real frontdoor home: a usable api_server key.
printf 'API_SERVER_KEY=%s\n' "frontdoor-units-api-server-key-0123456789" > "$home/.env"
chown 10000:10000 "$home/.env" && chmod 600 "$home/.env"
export HERMES_HOME="$home" OPC_GATEWAY_LOG="$home/sup.log"
if [ "$mode" = homecfg ]; then
  # No credentials in the environment, but the home config (writable by the uid-10000 agent and by
  # the dashboard's save_config) names a sign-in. Managed scope pins dashboard.basic_auth to the
  # (empty) env, so this must not turn the Webapp on.
  printf 'dashboard:\n  basic_auth:\n    username: opc\n    password: gate-pw\n' > "$home/config.yaml"
  chown 10000:10000 "$home/config.yaml"
fi
if [ "$mode" = creds ]; then
  export HERMES_DASHBOARD_BASIC_AUTH_USERNAME=opc
  export HERMES_DASHBOARD_BASIC_AUTH_PASSWORD_HASH="$(/opt/hermes-src/.venv/bin/python -c 'from plugins.dashboard_auth.basic import hash_password; print(hash_password("gate-pw"))')"
fi
/usr/local/bin/opc-gateway-supervisor.sh 2>/dev/null &
code=000
i=0
while [ "$i" -lt 120 ]; do
  i=$((i + 1))
  code="$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:9120/ 2>/dev/null)"
  case "$code" in 000|503) ;; *) break ;; esac
  grep -q "Webapp unavailable" "$home/sup.log" "$home"/logs/*.log 2>/dev/null && break
  sleep 1
done
login() {
  curl -s -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' \
    -d "{\"provider\":\"basic\",\"username\":\"opc\",\"password\":\"$1\"}" http://127.0.0.1:9120/auth/password-login
}
echo "root=$code"
echo "sessions=$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:9120/api/sessions)"
echo "badpw=$(login wrong)"
echo "goodpw=$(login gate-pw)"
sleep 3
echo "gateways=$(grep -l 'gateway.run' /proc/[0-9]*/cmdline 2>/dev/null | wc -l)"
grep -q "Webapp unavailable" "$home"/logs/*.log 2>/dev/null && echo "unavailable=yes" || echo "unavailable=no"
grep -q '"api_server"' "$home/gateway_state.json" 2>/dev/null && echo "api_server=yes" || echo "api_server=no"
[ -s "$home/gateway_state.json" ] && echo "state=yes" || echo "state=no"
SH
r="$(timeout 240 docker run --rm --network none -v "$T:/t" --entrypoint sh "$IMG" /t/gw.sh creds)" || fail "gateway (creds) run failed"
printf '%s\n' "$r" | grep -qx "root=302" && printf '%s\n' "$r" | grep -qx "sessions=401" \
  && printf '%s\n' "$r" | grep -qx "badpw=401" && printf '%s\n' "$r" | grep -qx "goodpw=200" \
  && printf '%s\n' "$r" | grep -qx "gateways=1" \
  || fail "Webapp with credentials: $(printf '%s' "$r" | tr '\n' ' ')"
pass "Webapp with credentials: / 302, /api/sessions 401, wrong password 401, right password 200, one gateway"
printf '%s\n' "$r" | grep -qx "state=yes" && printf '%s\n' "$r" | grep -qx "api_server=no" \
  || fail "chief gateway must not run api_server even with a usable API_SERVER_KEY in its home .env: $(printf '%s' "$r" | tr '\n' ' ')"
pass "no api_server platform despite a usable API_SERVER_KEY in the home .env (managed scope pins it off)"
r="$(timeout 240 docker run --rm --network none -v "$T:/t" --entrypoint sh "$IMG" /t/gw.sh nocreds)" || fail "gateway (nocreds) run failed"
printf '%s\n' "$r" | grep -qx "root=000" && printf '%s\n' "$r" | grep -qx "unavailable=yes" \
  && printf '%s\n' "$r" | grep -qx "gateways=1" \
  || fail "Webapp without credentials: $(printf '%s' "$r" | tr '\n' ' ')"
pass "Webapp without credentials: nothing on :9120, webapp unavailable, gateway still running"
r="$(timeout 240 docker run --rm --network none -v "$T:/t" --entrypoint sh "$IMG" /t/gw.sh homecfg)" || fail "gateway (homecfg) run failed"
printf '%s\n' "$r" | grep -qx "root=000" && printf '%s\n' "$r" | grep -qx "unavailable=yes" \
  && ! printf '%s\n' "$r" | grep -qx "goodpw=200" && printf '%s\n' "$r" | grep -qx "gateways=1" \
  || fail "home config.yaml dashboard.basic_auth must not enable the Webapp without .env credentials: $(printf '%s' "$r" | tr '\n' ' ')"
pass "home config.yaml dashboard.basic_auth.{username,password} without .env credentials: still nothing on :9120 (managed scope pins basic_auth)"

# ── 7. the config.yaml seed is never visible half-written ───────────────────
# hermes-dashboard shares this home: it waits for config.yaml to appear, then
# runs upstream's stage2 config migration on it. A seed written in place exists
# (empty) before its content lands; on a clean install the dashboard read that,
# saw schema 0 and replaced the seed with a bare _config_version file. Run the
# entrypoint's own seed block (host shell, no image) with a `cat` that records
# whether config.yaml is already visible while the seed content is written.
SEED_T="$(mktemp -d)"
awk '/^if \[ ! -f "\$HH\/config.yaml" \]; then$/ {on=1} on {print} on && /^fi$/ {exit}' \
  patches/buzz/frontdoor-entrypoint.sh > "$SEED_T/seed.sh"
grep -q 'seeded \$HH/config.yaml' "$SEED_T/seed.sh" || { rm -rf "$SEED_T"; fail "config.yaml seed block not found in frontdoor-entrypoint.sh"; }
# (the probe leaves a marker file: its stdout is the redirected seed itself)
SEED_OUT="$(HH="$SEED_T/home" OPC_CONFIG_VERSION=57 OPENAI_MODEL=unit-model sh -c '
  opc_yaml_quote() { printf "\"%s\"" "$1"; }
  cat() { if [ -e "$HH/config.yaml" ]; then : > "$HH/../visible-during-write"; fi; command cat "$@"; }
  OPC_FRONTDOOR_PROMPT="unit prompt"
  . "$1" 2>/dev/null
' sh "$SEED_T/seed.sh")"
SEED_FILE="$(command cat "$SEED_T/home/config.yaml" 2>/dev/null || true)"
SEED_LEFT="$(find "$SEED_T/home" -name '.config.yaml.opc-seed.*' | wc -l)"
[ -e "$SEED_T/visible-during-write" ] && SEED_OUT="visible-during-write"
rm -rf "$SEED_T"
case "$SEED_OUT" in *visible-during-write*) fail "config.yaml is visible before the seed content is written (write it aside and rename)";; esac
printf '%s\n' "$SEED_FILE" | grep -q '^  provider: memory_tencentdb$' && printf '%s\n' "$SEED_FILE" | grep -q '^  default: "unit-model"$' \
  && [ "$SEED_LEFT" = 0 ] || fail "seeded config.yaml incomplete or temp file left behind ($SEED_LEFT)"
pass "config.yaml seed lands whole (renamed into place; never visible empty to the dashboard)"

# ── 8. the root entrypoint drops agent-planted links that leave the home ─────
# Run the entrypoint's own scrub function (host shell, no image) over a home with
# links out (removed) and links that stay inside (kept); the targets stay intact.
L_T="$(mktemp -d)"
awk '/^# >>> opc_scrub_home_links$/ {on=1} on {print} /^# <<< opc_scrub_home_links$/ {exit}' \
  patches/buzz/frontdoor-entrypoint.sh > "$L_T/scrub.sh"
grep -q '^opc_drop_escaping_link()' "$L_T/scrub.sh" || { rm -rf "$L_T"; fail "opc_scrub_home_links not found in frontdoor-entrypoint.sh"; }
for p in .agent.nsec config.yaml .config/gh .opc/git logs/agent.log "'.omp/agent/*'"; do
  grep -A8 '^opc_scrub_home_links "\${HERMES_HOME' patches/buzz/frontdoor-entrypoint.sh | grep -qF -- " $p " \
    || { rm -rf "$L_T"; fail "the entrypoint's scrub list does not cover $p"; }
done
H="$L_T/home" O="$L_T/outside"
mkdir -p "$H/logs" "$H/.omp/agent" "$H/.config" "$O"
printf secret > "$O/target"
ln -s "$O/target" "$H/.agent.nsec"
ln -s "$O" "$H/.config/gh"
ln -s "$O/target" "$H/.omp/agent/models.yml"
ln -s "$O/missing" "$H/config.yaml"
printf mine > "$H/logs/real.log"
ln -s "$H/logs/real.log" "$H/logs/agent.log"
L_OUT="$(sh -c '. "$1"; opc_scrub_home_links "$2" .agent.nsec config.yaml .config .config/gh ".omp/agent/*" logs logs/agent.log' sh "$L_T/scrub.sh" "$H")"
L_LEFT="$(cd "$H" && find . -type l | sort | tr '\n' ' ')"
L_TGT="$(cat "$O/target")"
rm -rf "$L_T"
[ "$L_LEFT" = "./logs/agent.log " ] || fail "scrub left/removed the wrong links: $L_LEFT"
[ "$L_TGT" = secret ] || fail "scrub touched a link target"
[ "$(printf '%s\n' "$L_OUT" | grep -c WARNING)" = 4 ] || fail "scrub did not report each removed link: $L_OUT"
pass "entrypoint link scrub: 4 links out of the home removed (incl. dangling, dir, dir/*), the in-home link kept"
