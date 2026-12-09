#!/usr/bin/env bash
# Connectivity test for the OPC stack — runs against a LIVE stack
# (docker compose up -d first). Never touches the LLM: every probe is
# container state, HTTP endpoint, or a relay-local command.
#
# Waits up to ~5 min for services to become healthy (hermes has a 60s
# start_period), then probes. Exit code: 0 = all PASS, 1 = one or more FAIL.
set -uo pipefail
cd "$(dirname "$0")/.."

if [ ! -f .env ]; then echo "FAIL  no .env — run scripts/setup.sh first"; exit 1; fi
. "$(dirname "$0")/../scripts/load-env.sh"; opc_load_env ./.env

PASS=0; FAIL=0
check() { # check <label> <cmd...>
  local label="$1"; shift
  if "$@" >/dev/null 2>&1; then
    echo "PASS  $label"; PASS=$((PASS+1))
  else
    echo "FAIL  $label"; FAIL=$((FAIL+1))
  fi
}
http_ok() { # http_ok <url> [ok-codes...]  → exit 0 if status matches any
  local url="$1"; shift
  local want="${*:-200}"
  local code
  code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 "$url" 2>/dev/null || echo 000)"
  for w in $want; do [ "$code" = "$w" ] && return 0; done
  return 1
}
http_ok_host() { # http_ok_host <host> <port> <path> [ok-codes...] — loopback, custom Host
  local host="$1" port="$2" path="$3"; shift 3
  local want="${*:-200}"
  local code
  code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 \
      -H "Host: $host" "http://127.0.0.1:$port$path" 2>/dev/null || echo 000)"
  for w in $want; do [ "$code" = "$w" ] && return 0; done
  return 1
}
cid_of() { docker compose ps -a -q "$1" 2>/dev/null; } # container id by service name
service_state() { # <service> → healthy|running|exited|… 
  local cid; cid="$(cid_of "$1")"
  [ -n "$cid" ] || { echo missing; return; }
  docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$cid" 2>/dev/null
}
service_exitcode() { local cid; cid="$(cid_of "$1")"; docker inspect --format '{{.State.ExitCode}}' "$cid" 2>/dev/null; }

MAIN="buzz-db buzz-redis buzz-minio buzz frontdoor hermes hermes-dashboard paperclip tencentdb-core tencentdb-hub tencentdb-proxy"
ONESHOT="buzz-minio-init buzz-keys buzz-bootstrap tencentdb-bootstrap"

echo "── wait for services (up to 5 min) ──"
for i in $(seq 1 60); do
  ok=1
  for s in $MAIN; do
    st="$(service_state "$s")"
    if [ "$st" != healthy ] && [ "$st" != running ]; then ok=0; break; fi
  done
  [ "$ok" = 1 ] && break
  sleep 5
done
container_alive() { # <service> — healthy, or running when no healthcheck
  local st; st="$(service_state "$1")"
  [ "$st" = healthy ] || [ "$st" = running ]
}
oneshot_ok() { # <service> — exited 0
  [ "$(service_exitcode "$1")" = 0 ]
}
for s in $MAIN; do
  check "container $s ($(service_state "$s"))" container_alive "$s"
done
for s in $ONESHOT; do
  check "oneshot $s (exit 0)" oneshot_ok "$s"
done

echo "── HTTP endpoints (host → published ports) ──"
check "buzz relay REST  :${BUZZ_PORT:-3000}/_readiness" http_ok "http://127.0.0.1:${BUZZ_PORT:-3000}/_readiness" 200
# Single-community admission (BUZZ_MULTI_COMMUNITY_RELAY=false in compose):
# the relay serves ordinary traffic only for the RELAY_URL authority, and
# /_readiness above stays exempt. Both rows below are deliberate invariant
# checks, not incidental behaviour — turn the flag back on and the 404 goes
# green-as-200, which is what "one host = one community" is supposed to forbid.
# The canonical authority is host[:port] exactly as RELAY_URL spells it — the
# relay compares the whole Host header, so a URL with an explicit port (the
# fresh-install rehearsal's ws://<host>:4000) must keep it.
RELAY_HOST="${BUZZ_RELAY_URL#*://}"; RELAY_HOST="${RELAY_HOST%%/*}"
check "buzz relay serves canonical Host ($RELAY_HOST → NIP-11 200)" \
  http_ok_host "$RELAY_HOST" "${BUZZ_PORT:-3000}" /info 200
check "buzz relay rejects a non-canonical Host (→ 404)" \
  http_ok_host "127.0.0.1" "${BUZZ_PORT:-3000}" /info 404
check "hermes dashboard :${HERMES_DASHBOARD_PORT:-9119}/" http_ok "http://127.0.0.1:${HERMES_DASHBOARD_PORT:-9119}/" 200 401 302
check "hermes API       :${HERMES_API_PORT:-8642}/" http_ok "http://127.0.0.1:${HERMES_API_PORT:-8642}/" 200 401 403 404
# Expert agent profiles are served on the same port under /p/<name>.
#
# The 200 below is NOT self-standing: with multiplex OFF the /p/<name> prefix
# is ignored entirely (api_server._resolve_request_profile) and /v1/health is
# registered unconditionally, so it answers 200 for any prefix whatsoever —
# it would pass on a stack with no profiles at all. The row after it is the
# discriminator: an UNKNOWN profile must 404. That only happens when the
# prefix is actually resolved against the loaded profile set, which is
# precisely what GATEWAY_MULTIPLEX_PROFILES=1 plus a seeded
# /opt/data/profiles/<name> buys. Turn multiplex off, or lose the profile
# directory, and the 404 becomes a 200 and this goes red.
# (tests/scientist.sh asserts the credential half — the profile route
# accepts the profile's own key and rejects the default profile's.)
check "hermes scientist :${HERMES_API_PORT:-8642}/p/agt-scientist/" http_ok \
  "http://127.0.0.1:${HERMES_API_PORT:-8642}/p/agt-scientist/v1/health" 200
check "hermes unknown profile :${HERMES_API_PORT:-8642}/p/<none>/ -> 404" http_ok \
  "http://127.0.0.1:${HERMES_API_PORT:-8642}/p/no-such-expert/v1/health" 404
check "paperclip health :${PAPERCLIP_PORT:-3100}/api/health" http_ok "http://127.0.0.1:${PAPERCLIP_PORT:-3100}/api/health" 200
check "tencentdb core   :${TENCENTDB_CORE_PORT:-8420}/health" http_ok "http://127.0.0.1:${TENCENTDB_CORE_PORT:-8420}/health" 200
check "tencentdb panel  :${TENCENTDB_PANEL_PORT:-8125}/" http_ok "http://127.0.0.1:${TENCENTDB_PANEL_PORT:-8125}/" 200 302
check "tencentdb knowl. :${TENCENTDB_KNOWLEDGE_PORT:-8424}/docs" http_ok "http://127.0.0.1:${TENCENTDB_KNOWLEDGE_PORT:-8424}/docs" 200 302
check "tencentdb proxy  :${TENCENTDB_PROXY_PORT:-8096}/" http_ok "http://127.0.0.1:${TENCENTDB_PROXY_PORT:-8096}/" 200 401 403 404

# event bridge: liveness is internal-only (no published port), so ask it from
# inside the container. `degraded` is still HTTP 200 — the assertion is the
# status field, not the code, because a missing control key must not look like
# a dead service.
check "event-bridge health (ok)" \
  docker compose exec -T event-bridge python3 -c "import json,urllib.request,sys; b=json.load(urllib.request.urlopen('http://127.0.0.1:8645/v1/health')); sys.exit(0 if b.get('status')=='ok' else 1)"
check "event-bridge read API rejects a missing key (401)" \
  docker compose exec -T event-bridge python3 -c "import urllib.request,urllib.error,sys
try:
    urllib.request.urlopen('http://127.0.0.1:8645/v1/events', timeout=5); sys.exit(1)
except urllib.error.HTTPError as e:
    sys.exit(0 if e.code == 401 else 1)"

echo "── internal links ──"
# frontdoor (buzz-acp sidecar) must reach the relay with the agent's key —
# same invocation the register loop uses; exit 0 = relay reachable + agent OK.
#
# Pass the configured URL verbatim: the CLI speaks ws/wss and the relay binds
# its community to that host. Re-deriving an `http://` base here was how this
# gate went green while meaning nothing — with a wss:// tailnet URL the rewrite
# lands on port 80 and the check fails for a reason unrelated to the stack.
check "frontdoor → buzz relay (channels list)" \
  docker compose exec -T frontdoor sh -c 'buzz --relay "$BUZZ_RELAY_URL" --private-key "$(cat /keys/agent.nsec)" channels list'

echo
echo "result: ${PASS} pass, ${FAIL} fail"
[ "$FAIL" = 0 ]
