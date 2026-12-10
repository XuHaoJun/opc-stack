#!/bin/sh
# Live gate for the chief of staff's resident gateway and its Webapp (Hermes v1.0.0).
# Spec: docs/superpowers/specs/2026-12-10-hermes-v1-upgrade-design.md §2-§4, §7 and "驗證".
#
#   tests/webapp.sh            # against the stack ./.env names (COMPOSE_PROJECT_NAME, ports)
#
# Run it from the checkout whose .env names the stack under test: tests/fresh-install.sh runs gates
# inside its rehearsal clone, so the same file targets the side stack there and the live stack here.
#
# DISRUPTIVE, like tests/memory-scope.sh: it kills the frontdoor gateway (check 5), restarts the
# frontdoor container (check 6), recreates it without Webapp credentials and back (check 13), and
# edits then restores the frontdoor home's config.yaml (check 14). Buzz turns in flight during those
# windows wait or fail. Every model turn it spends is one short synthetic prompt.
#
# What it pins, one line per check:
#   1  signed out: / 302, /api/sessions 401, /api/ws 403
#   2  wrong password 401; right password 200 with a session cookie
#   3  signed in through the browser's path (gateway ticket → /api/ws, provider "basic"): a turn gets a
#      reply, and its session shows up in the dashboard's /api/sessions
#   4  exactly one `gateway run` in frontdoor, child of opc-gateway-supervisor.sh
#   5  killing it: a new one within 10 s, and check 1 passes again
#   6  `restart frontdoor`, then at once a Buzz-shaped ACP turn: it is answered, still one gateway and
#      one supervisor process, and it was sent before the gateway existed (the attach-only wait, R9)
#   7  gateway environ: no Buzz key/relay, dashboard password or signing secret, nostr key or git env
#      config; static agent env per the golden; GIT_CONFIG_GLOBAL file equals the golden
#   8  no `platforms__buzz` in the gateway logs; /api/status components.platforms.connected == 0
#   9  the Webapp port is published on 127.0.0.1 only
#   10 dashboard (observer): authenticated /api/ws refused, no gateway process
#   11 client-supplied memory_ingress (Buzz-shaped or `opc`) on prompt.submit: permission_denied
#   12 the Webapp session token cannot put a turn into TencentDB L0
#   13 fail closed: frontdoor without Webapp credentials has no Webapp, Buzz still answers
#   14 managed scope wins over the home's config.yaml; every profile config has ≤ 1 `platforms:`
set -eu
cd "$(dirname "$0")/.."
. scripts/load-env.sh; opc_load_env ./.env

PASS=0
FAIL=0
SKIP=0
pass() { printf 'ok    %s\n' "$1"; PASS=$((PASS + 1)); }
fail() { printf 'FAIL  %s\n' "$1"; FAIL=$((FAIL + 1)); }
skip() { printf 'skip  %s\n' "$1"; SKIP=$((SKIP + 1)); }
note() { printf 'note  %s\n' "$1"; }

PORT="${HERMES_WEBAPP_PORT:-9120}"
BASE="http://127.0.0.1:$PORT"
DASH="http://127.0.0.1:${HERMES_DASHBOARD_PORT:-9119}"
HH=/opt/data
RUN="$(date +%s)-$$"
echo "target: compose project ${COMPOSE_PROJECT_NAME:-opc}, Webapp $BASE, dashboard $DASH"

[ -n "${HERMES_DASHBOARD_USERNAME:-}" ] && [ -n "${HERMES_DASHBOARD_PASSWORD:-}" ] \
  || { echo "FAIL  HERMES_DASHBOARD_USERNAME/PASSWORD not set in ./.env — the Webapp is off by design, nothing to gate"; exit 1; }
# Credentials travel by environment (docker compose exec -e NAME), never argv.
WEBAPP_USER="$HERMES_DASHBOARD_USERNAME"
WEBAPP_PASSWORD="$HERMES_DASHBOARD_PASSWORD"
export WEBAPP_USER WEBAPP_PASSWORD

TMPDIR="$(mktemp -d)"
OVERRIDE="$TMPDIR/frontdoor-no-webapp-creds.yml"
CONFIG_BAK="$HH/.config.yaml.webapp-gate-$RUN"
OVERRIDE_ON=0
CONFIG_TOUCHED=0
cleanup() {
  # Whatever failed above, the frontdoor goes back to its .env credentials and its own config.yaml.
  if [ "$CONFIG_TOUCHED" = 1 ]; then
    docker compose exec -T -u 10000 frontdoor sh -c "[ -f '$CONFIG_BAK' ] && mv -f '$CONFIG_BAK' $HH/config.yaml" >/dev/null 2>&1 || true
  fi
  if [ "$OVERRIDE_ON" = 1 ]; then
    docker compose up -d frontdoor >/dev/null 2>&1 || true
  fi
  docker compose exec -T frontdoor rm -f /tmp/opc-webapp-client.py /tmp/opc-acp-turn.py >/dev/null 2>&1 || true
  rm -rf "$TMPDIR"
}
trap cleanup EXIT

kv() { printf '%s' "$1" | sed -n "s/^$2=//p" | head -1; }
code() { curl -s -o /dev/null -w '%{http_code}' --max-time "${CODE_TIMEOUT:-10}" "$@" 2>/dev/null || true; }
ws_code() { # <url> — HTTP status of a WebSocket upgrade (101 accepted, 403 refused before accept)
  CODE_TIMEOUT=5 code -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' \
    -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' "$1"
}
cid() { docker compose ps -a -q "$1" 2>/dev/null | head -1; }

push_fixtures() {
  docker compose cp tests/fixtures/webapp-client.py frontdoor:/tmp/opc-webapp-client.py >/dev/null \
    && docker compose cp tests/fixtures/acp-turn.py frontdoor:/tmp/opc-acp-turn.py >/dev/null
}
# client <cmd> <json>: tests/fixtures/webapp-client.py inside frontdoor, as the runtime uid.
client() {
  docker compose exec -T -u 10000 -e HOME=$HH -e HERMES_HOME=$HH -e WEBAPP_USER -e WEBAPP_PASSWORD \
    -e MEMORY_TENCENTDB_USER_ID="$GATE_USER" \
    frontdoor /opt/hermes-src/.venv/bin/python3 /tmp/opc-webapp-client.py "$1" "$2" 2>/dev/null \
    || printf 'CLIENT_TRANSPORT_FAIL=1\n'
}
# buzz_turn <prompt>: a Buzz-shaped turn — buzz-acp's own spawn path, as root through the wrapper.
buzz_turn() {
  docker compose exec -T frontdoor /opt/hermes-src/.venv/bin/python3 /tmp/opc-acp-turn.py \
    /usr/local/libexec/hermes "$1" 300 2>/dev/null || printf 'ERROR=transport\n'
}
buzz_ok() { # <acp-turn output>
  [ "$(kv "$1" STOP)" = "end_turn" ] && [ -n "$(kv "$1" STREAM_CHARS)" ] && [ "$(kv "$1" STREAM_CHARS)" -ge 1 ]
}
# gw_procs <service>: "<pid> <ppid>" per process running `… gateway run`. The pattern is split in
# quotes so this script's own command line (and its subshells') never matches it.
gw_procs() {
  docker compose exec -T "$1" sh -c 'me=$$; for d in /proc/[0-9]*; do p=${d#/proc/}; [ "$p" = "$me" ] && continue; c=$(tr "\0" " " < "$d/cmdline" 2>/dev/null) || continue; case "$c" in *" "gateway" "run*) echo "$p $(sed -n "s/^PPid:[[:space:]]*//p" "$d/status" 2>/dev/null)";; esac; done' 2>/dev/null || true
}
gw_count() { gw_procs "$1" | grep -c . || true; }
# sup_count: opc-gateway-supervisor.sh processes in frontdoor, a supervisor's own subshell forks
# (same cmdline, parent is a supervisor) counted once.
sup_count() {
  docker compose exec -T frontdoor /opt/hermes-src/.venv/bin/python3 -c '
import os
sup = {}
for d in os.listdir("/proc"):
    if not d.isdigit() or int(d) == os.getpid():
        continue
    try:
        argv = open("/proc/%s/cmdline" % d, "rb").read().split(b"\0")
        ppid = next(int(l.split()[1]) for l in open("/proc/%s/status" % d) if l.startswith("PPid:"))
    except (OSError, StopIteration, ValueError):
        continue
    if any(a.endswith(b"opc-gateway-supervisor.sh") for a in argv):
        sup[int(d)] = ppid
print(sum(1 for p, pp in sup.items() if pp not in sup))' 2>/dev/null | tr -d '\r\n' || true
}
wait_gateway() { # <seconds> [not-pid] — echo the pid of the single frontdoor gateway once there is one
  _i=0
  while [ "$_i" -lt "$1" ]; do
    _p="$(gw_procs frontdoor)"
    if [ "$(printf '%s\n' "$_p" | grep -c .)" = 1 ]; then
      _pid="${_p%% *}"
      [ "$_pid" != "${2:-}" ] && { echo "$_pid"; return 0; }
    fi
    sleep 1; _i=$((_i + 1))
  done
  return 1
}
wait_webapp() { # <seconds> — until the signed-out root answers 302
  _i=0
  while [ "$_i" -lt "$1" ]; do
    [ "$(code "$BASE/")" = 302 ] && return 0
    sleep 2; _i=$((_i + 2))
  done
  return 1
}
signed_out_codes() { echo "$(code "$BASE/") $(code "$BASE/api/sessions") $(ws_code "$BASE/api/ws")"; }
api_status() { # <python expr over the parsed JSON `s`> — on the Webapp's public /api/status
  curl -s --max-time 10 "$BASE/api/status" 2>/dev/null | python3 -c "import json,sys
try: s=json.load(sys.stdin)
except Exception: print('unreachable'); raise SystemExit
print($1)" 2>/dev/null || echo unreachable
}
# host_cookie <base>: sign in to a basic-auth surface from the host, print the Cookie header value.
host_cookie() {
  python3 - "$1" <<'PY'
import json, os, sys, urllib.request
req = urllib.request.Request(sys.argv[1] + "/auth/password-login", method="POST",
    data=json.dumps({"provider": "basic", "username": os.environ["WEBAPP_USER"],
                     "password": os.environ["WEBAPP_PASSWORD"]}).encode(),
    headers={"Content-Type": "application/json"})
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
try:
    with opener.open(req, timeout=20) as r:
        print("; ".join(c.split(";", 1)[0] for c in r.headers.get_all("Set-Cookie") or []))
except Exception:
    print("")
PY
}
login_code() { # <password-env-var> — status of a basic sign-in to the Webapp; cookies into $JAR
  python3 -c 'import json,os,sys; print(json.dumps({"provider":"basic","username":os.environ["WEBAPP_USER"],"password":os.environ[sys.argv[1]]}))' "$1" \
    | curl -s -o /dev/null -w '%{http_code}' --max-time 20 -c "$JAR" -H 'Content-Type: application/json' \
        --data-binary @- "$BASE/auth/password-login" 2>/dev/null || true
}

GATE_USER="$(docker compose exec -T frontdoor cat /keys/tencentdb-admin-user-id 2>/dev/null | tr -d '\r\n')"
[ -n "$GATE_USER" ] || GATE_USER="default"
push_fixtures || { echo "FAIL  could not copy the gate fixtures into frontdoor"; exit 1; }
wait_webapp 120 || note "Webapp root never answered 302 within 120 s; checks below will say what they see"

echo "── 1 signed out ──"
C1="$(signed_out_codes)"
if [ "$C1" = "302 401 403" ]; then
  pass "signed out: / 302, /api/sessions 401, /api/ws 403"
else
  fail "signed out: / 302, /api/sessions 401, /api/ws 403 (got: $C1)"
fi

echo "── 2 sign-in ──"
JAR="$TMPDIR/jar"
WRONG_PASSWORD="wrong-$RUN"; export WRONG_PASSWORD
BAD="$(login_code WRONG_PASSWORD)"
GOOD="$(login_code WEBAPP_PASSWORD)"
# HttpOnly cookies (all four the sign-in sets) are written to a Netscape jar as
# `#HttpOnly_<domain>...` lines: count those, skip only the real comments.
NCOOKIE="$(grep -cE '^(#HttpOnly_[^[:space:]]|[^#[:space:]])' "$JAR" 2>/dev/null || true)"
if [ "$BAD" = 401 ] && [ "$GOOD" = 200 ] && [ "$NCOOKIE" -ge 1 ]; then
  pass "wrong password 401, right password 200 with $NCOOKIE session cookie(s)"
else
  fail "wrong password 401, right password 200 with a cookie (got: wrong=$BAD right=$GOOD cookies=$NCOOKIE)"
fi

echo "── 3 browser path: turn + dashboard listing ──"
C3="opc webapp gate $RUN-$(cat /proc/sys/kernel/random/uuid 2>/dev/null || echo x). Reply with exactly the single word PONG and nothing else."
T3="$(client turn "$(python3 -c 'import json,sys; print(json.dumps({"auth":"basic","text":sys.argv[1],"timeout":300}))' "$C3")")"
S3="$(kv "$T3" SESSION_ID)"
echo "      $(printf '%s' "$T3" | grep -E '^(LOGIN|ME_PROVIDER|TICKET_STATUS|WS_STATUS|SUBPROTOCOL|SESSION_ID|SUBMIT_ERROR|COMPLETE|REPLY_LEN|STATUS)=' | tr '\n' ' ')"
PROVIDER3="$(kv "$T3" ME_PROVIDER)"
if [ "$(kv "$T3" TICKET_STATUS)" = 200 ] && [ "$(kv "$T3" WS_STATUS)" = 101 ] \
  && [ "$(kv "$T3" SUBPROTOCOL)" = hermes-gateway-v1 ] && [ "$PROVIDER3" = basic ]; then
  pass "socket opened with a gateway ticket (hermes-gateway-v1), login provider \"basic\""
else
  fail "socket opened with a gateway ticket (hermes-gateway-v1), login provider \"basic\" (provider='$PROVIDER3')"
fi
if [ -n "$S3" ] && [ -z "$(kv "$T3" SUBMIT_ERROR)" ] && [ "$(kv "$T3" COMPLETE)" = 1 ] \
  && [ -n "$(kv "$T3" REPLY_LEN)" ] && [ "$(kv "$T3" REPLY_LEN)" -ge 1 ]; then
  pass "Webapp turn answered (session $S3)"
else
  fail "Webapp turn answered"
fi
DCOOKIE="$(host_cookie "$DASH")"
LISTED=0
if [ -n "$S3" ] && [ -n "$DCOOKIE" ]; then
  for _i in 1 2 3 4 5 6; do
    if curl -s --max-time 15 -H "Cookie: $DCOOKIE" "$DASH/api/sessions?limit=100" 2>/dev/null | grep -qF "\"$S3\""; then
      LISTED=1; break
    fi
    sleep 5
  done
fi
if [ "$LISTED" = 1 ]; then
  pass "the Webapp session is listed by the dashboard's /api/sessions"
else
  fail "the Webapp session is listed by the dashboard's /api/sessions (dashboard login: $([ -n "$DCOOKIE" ] && echo ok || echo failed))"
fi

echo "── 4 one supervised gateway ──"
P4="$(gw_procs frontdoor)"
N4="$(printf '%s\n' "$P4" | grep -c . || true)"
GW="${P4%% *}"
PARENT4=""
if [ "$N4" = 1 ]; then
  PPID4="$(printf '%s' "$P4" | awk '{print $2}')"
  PARENT4="$(docker compose exec -T frontdoor sh -c "tr '\0' ' ' < /proc/$PPID4/cmdline" 2>/dev/null || true)"
fi
case "$PARENT4" in
  *opc-gateway-supervisor.sh*) pass "exactly one gateway run (pid $GW), child of opc-gateway-supervisor.sh" ;;
  *) fail "exactly one gateway run, child of opc-gateway-supervisor.sh (count=$N4 parent='$PARENT4')" ;;
esac

echo "── 5 supervisor restarts a killed gateway ──"
if [ "$N4" = 1 ]; then
  T5="$(date +%s)"
  docker compose exec -T frontdoor kill "$GW" >/dev/null 2>&1 || true
  if NEW5="$(wait_gateway 10 "$GW")"; then
    pass "killed gateway $GW replaced by $NEW5 after $(( $(date +%s) - T5 )) s"
  else
    fail "killed gateway $GW replaced within 10 s (now: $(gw_procs frontdoor | tr '\n' ' '))"
  fi
  if wait_webapp 120 && [ "$(signed_out_codes)" = "302 401 403" ]; then
    pass "check 1 passes again after the restart ($(( $(date +%s) - T5 )) s after the kill)"
  else
    fail "check 1 passes again after the restart (got: $(signed_out_codes))"
  fi
else
  fail "killed gateway replaced within 10 s (no single gateway to kill)"
fi

echo "── 6 cold boot: restart frontdoor, Buzz turn at once ──"
T6="$(date +%s)"
docker compose restart frontdoor >/dev/null 2>&1 || true
_i=0
while [ "$_i" -lt 60 ] && [ "$(docker inspect -f '{{.State.Running}}' "$(cid frontdoor)" 2>/dev/null)" != true ]; do
  sleep 1; _i=$((_i + 1))
done
T6R="$(date +%s)"
B6="$(buzz_turn "opc webapp gate cold-boot probe $RUN. Reply with exactly the single word PING and nothing else.")"
T6D="$(date +%s)"
N6="$(gw_count frontdoor)"
SUP6="$(sup_count)"
T6ISO="$(date -u -d "@$T6" +%Y-%m-%dT%H:%M:%SZ)"
STARTLINES6="$(docker compose exec -T frontdoor cat $HH/logs/gateway-supervisor.log 2>/dev/null \
  | awk -v t="$T6ISO" '$1 == "[gateway-supervisor]" && $2 >= t && / starting: /')"
STARTS6="$(printf '%s\n' "$STARTLINES6" | grep -c . || true)"
FIRST6="$(printf '%s\n' "$STARTLINES6" | awk 'NF {print $2; exit}')"
SENT6="$(kv "$B6" SENT_AT)"
GWSEND6="$(kv "$B6" GW_AT_SEND)"
# Which path the turn exercised (spec R9): sent while no gateway process existed yet means the
# attach-only client had to wait for the supervisor's gateway (attach_wait on absent/starting);
# sent with one already running is the plain attach. Sampled inside the client process, just
# before it spawned `hermes acp`, and cross-checked against the supervisor's first start after the
# restart (log timestamps have 1 s resolution, hence >=).
if [ "$GWSEND6" = 0 ] && [ -n "$FIRST6" ] && [ -n "$SENT6" ] && awk -v a="$FIRST6" -v b="$SENT6" 'BEGIN { exit !(a >= b) }'; then
  PATH6="absent-at-send (attach_wait)"
else
  PATH6="gateway-already-running (plain attach)"
fi
echo "      restart→running $(( T6R - T6 )) s, turn sent at once, answered after $(( T6D - T6R )) s; path: $PATH6 (gateways at send ${GWSEND6:-?}, sent $SENT6, first supervisor start ${FIRST6:-none})"
echo "      $(printf '%s' "$B6" | grep -E '^(STOP|STREAM_CHARS|ELAPSED|ERROR)=' | tr '\n' ' ')"
if buzz_ok "$B6" && [ "$N6" = 1 ] && [ "$STARTS6" = 1 ] && [ "$SUP6" = 1 ]; then
  pass "Buzz turn sent right after restart is answered; one gateway, one supervisor process, one supervisor start"
else
  fail "Buzz turn sent right after restart is answered; one gateway, one supervisor process, one supervisor start (gateways=$N6 supervisors=$SUP6 starts=$STARTS6)"
fi
case "$PATH6" in
  absent-at-send*) pass "the turn was sent before the gateway existed: the attach-only wait path (R9) ran" ;;
  *) fail "the turn was sent before the gateway existed (R9 path not exercised: $PATH6)" ;;
esac
wait_webapp 120 || true

echo "── 7 gateway environment ──"
GW="$(wait_gateway 60 || true)"
GW_ENV=""
[ -n "$GW" ] && GW_ENV="$(docker compose exec -T -u 10000:10000 frontdoor sh -c "tr '\0' '\n' < /proc/$GW/environ" 2>/dev/null || true)"
if printf '%s\n' "$GW_ENV" | grep -q '^HERMES_HOME='; then
  LEAK=""
  for v in BUZZ_PRIVATE_KEY BUZZ_RELAY_URL HERMES_DASHBOARD_BASIC_AUTH_PASSWORD HERMES_DASHBOARD_PASSWORD \
           HERMES_DASHBOARD_BASIC_AUTH_SECRET NOSTR_PRIVATE_KEY GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT; do
    printf '%s\n' "$GW_ENV" | grep -q "^$v=" && LEAK="$LEAK $v"
  done
  # Values, not only names: the secret must not reach the gateway under any other name either.
  # Compared in-process and reported by placeholder; the values themselves are never printed.
  [ -n "${WEBAPP_PASSWORD:-}" ] && printf '%s\n' "$GW_ENV" | grep -qF -- "$WEBAPP_PASSWORD" && LEAK="$LEAK <dashboard-password-value>"
  NSEC7="$(docker compose exec -T frontdoor cat /keys/agent.nsec 2>/dev/null | tr -d '\r\n' || true)"
  [ -n "$NSEC7" ] && printf '%s\n' "$GW_ENV" | grep -qF -- "$NSEC7" && LEAK="$LEAK <agent-nsec-value>"
  unset NSEC7
  MISSING="$(printf '%s\n' "$GW_ENV" | python3 -c 'import json,sys
env=set(sys.stdin.read().splitlines())
g=json.load(open(sys.argv[1]))
print(" ".join(k for k,v in g["env"].items() if "%s=%s"%(k,v) not in env))' tests/fixtures/frontdoor-agent-git-golden.json)"
  if [ -z "$LEAK" ] && [ -z "$MISSING" ]; then
    pass "gateway env: no Buzz key/relay, dashboard password (name or value) or secret, nostr key (name or value), git env config; golden static env present"
  else
    fail "gateway env (carries:${LEAK:- none}; lacks: ${MISSING:-none})"
  fi
  G7="$(printf '%s\n' "$GW_ENV" | sed -n 's/^GIT_CONFIG_GLOBAL=//p')"
  docker compose exec -T -u 10000:10000 frontdoor git config --file "$G7" --list > "$TMPDIR/agent-git.list" 2>/dev/null || true
  PUB7="$(docker compose exec -T frontdoor cat /keys/agent.pub 2>/dev/null | tr -d '\r\n' || true)"
  RH7="$(python3 - "${BUZZ_RELAY_URL:-ws://localhost:3000}" <<'PY'
import sys
from urllib.parse import urlsplit
u = urlsplit(sys.argv[1])
scheme = {"wss": "https", "https": "https", "ws": "http", "http": "http"}[u.scheme.lower()]
host = u.hostname.lower()
netloc = host if u.port in (None, {"https": 443, "http": 80}[scheme]) else "%s:%d" % (host, u.port)
print(("%s://%s%s" % (scheme, netloc, u.path or "/")).rstrip("/"),
      "buzz" if host.startswith("localhost") or host.startswith("127.") else host)
PY
)"
  if [ "$G7" = "$HH/.opc/git/config" ] \
    && python3 tests/fixtures/compare-agent-git-golden.py tests/fixtures/frontdoor-agent-git-golden.json \
         "$TMPDIR/agent-git.list" "$HH/.config/git/config" "$PUB7" "${RH7% *}" "${RH7#* }" "$HH/.opc/git"; then
    pass "GIT_CONFIG_GLOBAL=$G7 equals the golden (gh config included first)"
  else
    fail "GIT_CONFIG_GLOBAL file equals the golden (GIT_CONFIG_GLOBAL='$G7')"
  fi
else
  fail "gateway environ readable as the runtime uid (pid '${GW:-none}')"
  fail "GIT_CONFIG_GLOBAL file equals the golden (no environ)"
fi

echo "── 8 no messaging platform ──"
# Only lines since the current gateway started count: after an in-place upgrade the logs still hold earlier-era lines. Cutoff = last supervisor "starting:" (UTC).
CUT8="$(docker compose exec -T frontdoor sh -c "grep -o '^\[gateway-supervisor\] [0-9T:-]*Z starting:' $HH/logs/gateway-supervisor.log | tail -1 | awk '{print \$2}' | sed -e 's/T/ /' -e 's/Z\$//'" 2>/dev/null | tr -d '\r' || true)"
BUZZLOG=""; CUTOK=0
if printf '%s' "$CUT8" | grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}$'; then
  CUTOK=1
  BUZZLOG="$(docker compose exec -T frontdoor sh -c "cd $HH/logs && awk -v c='$CUT8' 'index(\$0, \"platforms__buzz\") && substr(\$0,1,19) >= c {print FILENAME; nextfile}' *.log 2>/dev/null" 2>/dev/null | tr '\n' ' ' || true)"
fi
echo "  cutoff (current gateway start, UTC): ${CUT8:-unknown}"
GWLOG8="$(docker compose exec -T frontdoor sh -c "wc -c < $HH/logs/gateway-supervisor.log" 2>/dev/null | tr -d ' \r\n' || true)"
CONNECTED="$(api_status 's["components"]["platforms"]["connected"]')"
if [ "$CUTOK" = 1 ] && [ -z "$BUZZLOG" ] && [ -n "$GWLOG8" ] && [ "$GWLOG8" -gt 0 ] && [ "$CONNECTED" = 0 ]; then
  pass "no platforms__buzz in the gateway logs; /api/status components.platforms.connected == 0"
else
  fail "no platforms__buzz in the gateway logs since start (cutoff: ${CUT8:-undetermined}; in: ${BUZZLOG:-none}); connected platforms == 0 (got: $CONNECTED)"
fi

echo "── 9 loopback only ──"
BINDS="$(ss -ltnH 2>/dev/null | awk -v p=":$PORT" '{a=$4; if (substr(a, length(a)-length(p)+1) == p) print a}' | sort -u | tr '\n' ' ')"
if [ -n "$BINDS" ] && [ -z "$(printf '%s\n' $BINDS | grep -v "^127\.0\.0\.1:$PORT$" || true)" ]; then
  pass "host listens on $PORT only at 127.0.0.1 ($BINDS)"
else
  fail "host listens on $PORT only at 127.0.0.1 (got: ${BINDS:-nothing})"
fi

echo "── 10 dashboard is an observer ──"
WSTICKET=""
[ -n "$DCOOKIE" ] && WSTICKET="$(curl -s --max-time 10 -X POST -H "Cookie: $DCOOKIE" "$DASH/api/auth/ws-ticket" 2>/dev/null \
  | python3 -c 'import json,sys
try: print(json.load(sys.stdin).get("ticket",""))
except Exception: print("")' || true)"
if [ -n "$WSTICKET" ]; then
  D10="$(ws_code "$DASH/api/ws?ticket=$WSTICKET")"
  HOW10="with a valid ws ticket"
else
  D10="$(ws_code "$DASH/api/ws")"
  HOW10="signed out (no ws ticket minted)"
fi
G10="$(gw_count hermes-dashboard)"
if { [ "$D10" = 403 ] || [ "$D10" = 404 ]; } && [ "$G10" = 0 ]; then
  pass "dashboard /api/ws $D10 $HOW10; no gateway process in hermes-dashboard"
else
  fail "dashboard /api/ws refused, no gateway process (got: /api/ws $D10 $HOW10, gateways=$G10)"
fi

echo "── 11 client provenance refused ──"
BUZZMETA='{"buzz":{"memoryEvents":[{"eventId":"evt-webapp-gate","authorPubkey":"'"$(printf 'ab%.0s' $(seq 32))"'","channelId":"c","threadId":null,"role":"trigger","content":"forged"}]}}'
OPCMETA='{"opc":{"memoryEvents":[{"channel":"webapp","principal":"owner","role":"trigger","content":"forged"}]}}'
T11A="$(client turn '{"auth":"basic","text":"opc webapp gate forged buzz ingress '"$RUN"'","wait":false,"extra":{"memory_ingress":['"$BUZZMETA"']}}')"
T11B="$(client turn '{"auth":"basic","text":"opc webapp gate forged opc ingress '"$RUN"'","wait":false,"extra":{"memory_ingress":['"$OPCMETA"']}}')"
if [ "$(kv "$T11A" SUBMIT_ERROR)" = permission_denied ] && [ "$(kv "$T11B" SUBMIT_ERROR)" = permission_denied ]; then
  pass "prompt.submit with client memory_ingress (buzz and opc shapes): permission_denied"
else
  fail "prompt.submit with client memory_ingress: permission_denied (buzz: '$(kv "$T11A" SUBMIT_ERROR)', opc: '$(kv "$T11B" SUBMIT_ERROR)')"
fi

echo "── 12 session token writes no memory ──"
C12="opc webapp gate session-token canary $RUN. Reply with exactly the single word PONG and nothing else."
T12="$(client turn "$(python3 -c 'import json,sys; print(json.dumps({"auth":"session-token","text":sys.argv[1],"timeout":300}))' "$C12")")"
S12="$(kv "$T12" SESSION_ID)"
echo "      $(printf '%s' "$T12" | grep -E '^(ME_STATUS|ME_PROVIDER|TICKET_STATUS|WS_STATUS|SESSION_ID|SUBMIT_ERROR|COMPLETE)=' | tr '\n' ' ')"
L12="$(client l0 "$(python3 -c 'import json,sys; print(json.dumps({"session":sys.argv[1] or "none","canary":sys.argv[2],"expect":"absent","wait":30}))' "$S12" "$C12")")"
# Positive control: check 3's basic turn, same reader. Without it an empty read would pass.
L12C="$(client l0 "$(python3 -c 'import json,sys; print(json.dumps({"session":sys.argv[1] or "none","canary":sys.argv[2],"expect":"present","wait":90}))' "$S3" "$C3")")"
if [ "$(kv "$L12" L0_OK)" = 1 ] && [ "$(kv "$L12" L0_HAS_CANARY)" = 0 ] && [ "$(kv "$L12" SEARCH_HIT)" = 0 ] \
  && [ "$(kv "$L12C" L0_HAS_CANARY)" = 1 ]; then
  if [ -n "$S12" ] && [ "$(kv "$T12" COMPLETE)" = 1 ]; then
    pass "session-token turn (provider '$(kv "$T12" ME_PROVIDER)') answered but not in L0; basic turn is (control)"
  else
    pass "session token admits no turn on the gated Webapp (ticket $(kv "$T12" TICKET_STATUS), socket $(kv "$T12" WS_STATUS)); nothing in L0; basic turn is (control)"
  fi
else
  fail "session-token turn not in L0, basic turn in L0 (token: $(printf '%s' "$L12" | tr '\n' ' '); control: $(printf '%s' "$L12C" | tr '\n' ' '))"
fi

echo "── 13 fail closed without Webapp credentials ──"
cat > "$OVERRIDE" <<'YML'
services:
  frontdoor:
    environment:
      HERMES_DASHBOARD_BASIC_AUTH_USERNAME: ""
      HERMES_DASHBOARD_PASSWORD: ""
YML
unavailable_count() {
  docker compose exec -T frontdoor sh -c "cat $HH/logs/*.log 2>/dev/null | grep -c 'Webapp unavailable'" 2>/dev/null | tr -d ' \r\n' || true
}
UNAV0="$(unavailable_count)"; [ -n "$UNAV0" ] || UNAV0=0
OVERRIDE_ON=1
docker compose -f docker-compose.yml -f "$OVERRIDE" up -d frontdoor >/dev/null 2>&1 || true
push_fixtures || true
GW13="$(wait_gateway 120 || true)"
UNAVAILABLE13=0
for _i in $(seq 1 30); do
  _n="$(unavailable_count)"
  if [ -n "$_n" ] && [ "$_n" -gt "$UNAV0" ]; then
    UNAVAILABLE13=1; break
  fi
  sleep 2
done
ROOT13="$(code "$BASE/")"
STATUS13="$(api_status 's.get("gateway_state")')"
B13="$(buzz_turn "opc webapp gate fail-closed probe $RUN. Reply with exactly the single word PING and nothing else.")"
echo "      gateway=${GW13:-none} webapp-root=$ROOT13 /api/status=$STATUS13 unavailable-logged=$UNAVAILABLE13; $(printf '%s' "$B13" | tr '\n' ' ')"
if [ -n "$GW13" ] && [ "$ROOT13" = 000 ] && [ "$STATUS13" = unreachable ] && [ "$UNAVAILABLE13" = 1 ]; then
  pass "no credentials: gateway up, nothing listening on the Webapp port, 'Webapp unavailable' logged"
else
  fail "no credentials: gateway up, nothing on the Webapp port, 'Webapp unavailable' logged"
fi
if buzz_ok "$B13"; then
  pass "no credentials: Buzz turn still answered"
else
  fail "no credentials: Buzz turn still answered"
fi
docker compose up -d frontdoor >/dev/null 2>&1 || true
OVERRIDE_ON=0
push_fixtures || true
if wait_gateway 120 >/dev/null && wait_webapp 180 && [ "$(signed_out_codes)" = "302 401 403" ]; then
  pass "restored with the .env credentials: Webapp back, check 1 passes"
else
  fail "restored with the .env credentials: Webapp back (got: $(signed_out_codes))"
fi

echo "── 14 managed scope wins ──"
effective() {
  docker compose exec -T -u 10000 -e HOME=$HH -e HERMES_HOME=$HH frontdoor /opt/hermes-src/.venv/bin/python3 -c \
    'from hermes_cli.config import load_config; c=load_config(); print(c["kanban"]["dispatch_in_gateway"], c["platforms"]["buzz"]["enabled"])' 2>/dev/null | tail -1 || true
}
if docker compose exec -T -u 10000 frontdoor cp -p $HH/config.yaml "$CONFIG_BAK" 2>/dev/null; then
  CONFIG_TOUCHED=1
  docker compose exec -T -u 10000 frontdoor /opt/hermes-src/.venv/bin/python3 -c '
from ruamel.yaml import YAML
y = YAML()
p = "/opt/data/config.yaml"
c = y.load(open(p)) or {}
c.setdefault("kanban", {})["dispatch_in_gateway"] = True
c.setdefault("platforms", {}).setdefault("buzz", {})["enabled"] = True
y.dump(c, open(p, "w"))' >/dev/null 2>&1 || true
  WRITTEN14="$(docker compose exec -T -u 10000 frontdoor /opt/hermes-src/.venv/bin/python3 -c '
from ruamel.yaml import YAML; c = YAML(typ="safe").load(open("/opt/data/config.yaml")); print(c["kanban"]["dispatch_in_gateway"], c["platforms"]["buzz"]["enabled"])' 2>/dev/null | tr -d '\r' || true)"
  OLD14="$(wait_gateway 30 || true)"
  [ -n "$OLD14" ] && docker compose exec -T frontdoor kill "$OLD14" >/dev/null 2>&1 || true
  NEW14="$(wait_gateway 60 "$OLD14" || true)"
  wait_webapp 120 || true
  EFF14="$(effective)"
  # `hermes config show` lists the administrator-managed leaves; the values come from load_config().
  SHOW14="$(docker compose exec -T -u 10000 -e HOME=$HH -e HERMES_HOME=$HH frontdoor /opt/hermes-src/.venv/bin/hermes config show 2>/dev/null \
    | grep -o 'Managed config keys:.*' | grep -oE 'kanban\.dispatch_in_gateway|platforms\.buzz\.enabled' | tr '\n' ' ' || true)"
  CONN14="$(api_status 's["components"]["platforms"]["connected"]')"
  echo "      home file now: $WRITTEN14; effective: $EFF14; config show: $SHOW14; connected platforms: $CONN14"
  if [ "$WRITTEN14" = "True True" ] && [ -n "$NEW14" ] && [ "$EFF14" = "False False" ] && [ "$CONN14" = 0 ] \
    && [ "$SHOW14" = "kanban.dispatch_in_gateway platforms.buzz.enabled " ]; then
    pass "home config sets kanban dispatch + Buzz platform true; after a gateway restart both are still false, 0 platforms"
  else
    fail "managed scope wins over the home config (written: '$WRITTEN14', restarted: '${NEW14:-no}', effective: '$EFF14', connected: '$CONN14')"
  fi
  docker compose exec -T -u 10000 frontdoor mv -f "$CONFIG_BAK" $HH/config.yaml >/dev/null 2>&1 && CONFIG_TOUCHED=0
  OLD14="$(wait_gateway 30 || true)"
  [ -n "$OLD14" ] && docker compose exec -T frontdoor kill "$OLD14" >/dev/null 2>&1 || true
  wait_gateway 60 "$OLD14" >/dev/null || true
  wait_webapp 120 || true
else
  fail "managed scope wins over the home config (could not back up $HH/config.yaml)"
fi
[ "$CONFIG_TOUCHED" = 0 ] && pass "frontdoor config.yaml restored" || fail "frontdoor config.yaml restored"
PLAT14=""
for svc in frontdoor hermes; do
  PLAT14="$PLAT14$(docker compose exec -T "$svc" sh -c 'for f in /opt/data/config.yaml /opt/data/profiles/*/config.yaml; do [ -f "$f" ] && echo "'"$svc"':$f=$(grep -c "^platforms:" "$f")"; done' 2>/dev/null | tr '\n' ' ' || true)"
done
if [ -n "$PLAT14" ] && ! printf '%s\n' $PLAT14 | grep -qvE '=(0|1)$'; then
  pass "every profile config.yaml has at most one platforms: ($PLAT14)"
else
  fail "every profile config.yaml has at most one platforms: (${PLAT14:-none found})"
fi

echo
printf 'result: %d pass, %d fail, %d skip\n' "$PASS" "$FAIL" "$SKIP"
[ "$FAIL" -eq 0 ]
