#!/usr/bin/env python3
"""The chief Webapp's browser path, scripted. Runs INSIDE the frontdoor container
(tests/webapp.sh, tests/memory-scope.sh) with the image's venv python, which carries
`websockets`; the Webapp listener is the gateway's, on container port 9120.

    python3 webapp-client.py turn  '<json>'   # sign in, open /api/ws, create a session, submit
    python3 webapp-client.py l0    '<json>'   # read the frontdoor's TencentDB L0 / recall
    python3 webapp-client.py msgs  '<json>'   # count state.db messages of a session

Prints `KEY=value` lines; exit 0 on every exercised path, the shell gate asserts.

The browser path, as upstream's Webapp bundle walks it (apps/desktop/src/lib/browser-transport.ts):
  1. sign in: POST /auth/password-login {provider:"basic", username, password} sets the cookies
     (or, for the deployment session token, the X-Hermes-Session-Token header on every call);
  2. POST /api/webapp/socket-ticket?socket=gateway mints a one-use GATEWAY ticket for that login;
  3. dial /api/ws?native_dial=browser offering ["hermes-gateway-v1", "hermes-gateway-ticket.<t>"]:
     the upgrade gate redeems the ticket as the login's identity (hermes_cli/web_server_chat.py
     _consume_ws_ticket) and selects the canonical protocol;
  4. canonical JSON-RPC: session.create, prompt.submit, events until message.complete.
The plugin-ticket subprotocol and the native X-Hermes-Gateway-Ticket header are NOT used: those are
other surfaces' credentials, and only the ticket path carries the login's provider onto the socket.

Credentials come from the environment, never argv: WEBAPP_USER / WEBAPP_PASSWORD.
"""
import asyncio
import json
import os
import sys
import time
import urllib.error
import urllib.request
import uuid

BASE = os.environ.get("WEBAPP_BASE", "http://127.0.0.1:9120")
HOME = os.environ.get("HERMES_HOME", "/opt/data")


def out(**kv):
    for k, v in kv.items():
        if isinstance(v, bool):
            v = int(v)
        print("%s=%s" % (k, "" if v is None else str(v).replace("\n", " ")))
    sys.stdout.flush()


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *a, **kw):
        return None


_OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}), _NoRedirect)


def http(method, path, body=None, headers=None):
    data = json.dumps(body).encode() if body is not None else None
    h = dict(headers or {})
    if data is not None:
        h["Content-Type"] = "application/json"
    req = urllib.request.Request(BASE + path, data=data, method=method, headers=h)
    try:
        with _OPENER.open(req, timeout=30) as r:
            return r.status, r.headers, r.read()
    except urllib.error.HTTPError as e:
        return e.code, e.headers, e.read()
    except OSError as e:
        return 0, {}, str(e).encode()


def sign_in(auth):
    """(status, headers-to-send) for *auth*: ``basic`` signs in; ``session-token`` reads the token."""
    if auth == "basic":
        status, headers, _ = http("POST", "/auth/password-login", {
            "provider": "basic", "username": os.environ.get("WEBAPP_USER", ""),
            "password": os.environ.get("WEBAPP_PASSWORD", "")})
        cookies = [c.split(";", 1)[0] for c in (headers.get_all("Set-Cookie") or [])] if status == 200 else []
        return status, ({"Cookie": "; ".join(cookies)} if cookies else {})
    if auth == "session-token":
        try:
            token = open(os.path.join(HOME, "webapp", "session-token"), encoding="utf-8").read().strip()
        except OSError:
            return 0, {}
        return (200 if token else 0), {"X-Hermes-Session-Token": token}
    return 0, {}


async def turn(a):
    from websockets.asyncio.client import connect
    from websockets.exceptions import InvalidStatus

    login, headers = sign_in(a.get("auth", "basic"))
    st, _, body = http("GET", "/api/auth/me", headers=headers)
    provider = ""
    if st == 200:
        try:
            provider = json.loads(body).get("provider", "")
        except ValueError:
            pass
    out(LOGIN=login, ME_STATUS=st, ME_PROVIDER=provider)
    st, _, body = http("POST", "/api/webapp/socket-ticket?socket=gateway", headers=headers)
    ticket = ""
    if st == 200:
        try:
            ticket = json.loads(body).get("ticket", "")
        except ValueError:
            pass
    out(TICKET_STATUS=st, TICKET=bool(ticket))
    url = BASE.replace("http:", "ws:", 1) + "/api/ws?native_dial=browser"
    protocols = ["hermes-gateway-v1", "hermes-gateway-ticket." + ticket]
    if not ticket:
        token = headers.get("X-Hermes-Session-Token")
        if not token:
            return
        # The session token cannot mint a ticket behind the sign-in gate; its other way in is the
        # token-mode socket credential (``?token=``). Tried so the gate sees every route it has.
        url += "&token=" + token
        protocols = ["hermes-gateway-v1"]
    try:
        ws_cm = connect(url, origin=BASE, proxy=None, max_size=16 * 1024 * 1024, open_timeout=20,
                        subprotocols=protocols)
        ws = await ws_cm.__aenter__()
    except InvalidStatus as exc:
        out(WS_STATUS=exc.response.status_code)
        return
    out(WS_STATUS=101, SUBPROTOCOL=ws.subprotocol or "")
    events = []
    seq = [0]

    async def rpc(method, timeout=60, **params):
        seq[0] += 1
        rid = seq[0]
        await ws.send(json.dumps({"jsonrpc": "2.0", "id": rid, "method": method, "params": params}))
        async with asyncio.timeout(timeout):
            while True:
                frame = json.loads(await ws.recv())
                if frame.get("id") == rid:
                    return frame
                if frame.get("method"):
                    events.append(frame)

    async def until(pred, timeout):
        for frame in events:
            if pred(frame):
                return frame
        try:
            async with asyncio.timeout(timeout):
                while True:
                    frame = json.loads(await ws.recv())
                    if frame.get("method"):
                        events.append(frame)
                        if pred(frame):
                            return frame
        except TimeoutError:
            return None

    try:
        created = await rpc("session.create", request_id=uuid.uuid4().hex)
        if "error" in created:
            out(CREATE_ERROR=json.dumps(created["error"])[:300])
            return
        snap = created.get("result") or {}
        sid = snap.get("stored_session_id") or snap.get("session_id") or ""
        out(SESSION_ID=sid)
        params = {"session_id": sid, "input_id": uuid.uuid4().hex, "text": a["text"], **(a.get("extra") or {})}
        submitted = await rpc("prompt.submit", **params)
        if "error" in submitted:
            err = submitted["error"] or {}
            data = err.get("data") if isinstance(err.get("data"), dict) else {}
            out(SUBMIT_ERROR=err.get("message") or data.get("reason") or "error")
            return
        admission = (submitted.get("result") or {}).get("admission_id", "")
        out(SUBMIT_ERROR="", ADMISSION=admission)
        if a.get("wait", True):
            done = await until(lambda f: (f.get("params") or {}).get("type") == "message.complete"
                               and (f.get("params") or {}).get("session_id") == sid
                               and ((f["params"].get("payload") or {}).get("admission_id") in (None, admission)),
                               float(a.get("timeout", 300)))
            payload = ((done or {}).get("params") or {}).get("payload") or {}
            text = payload.get("text") or payload.get("final_response") or ""
            if not text and done is not None:
                receipt = await rpc("prompt.receipt", session_id=sid, admission_id=admission, include_result=True)
                res = (receipt.get("result") or {}).get("result") or {}
                text = res.get("final_response") or ""
            out(COMPLETE=done is not None, REPLY_LEN=len(text),
                STATUS=payload.get("status", ""), EVENT_TYPES=",".join(sorted({
                    (f.get("params") or {}).get("type", "?") for f in events}))[:400])
        if a.get("slash"):
            reply = await rpc("slash.exec", session_id=sid, command=a["slash"])
            if "error" in reply:
                out(SLASH_ERROR=(reply["error"] or {}).get("message", "error"))
            else:
                res = reply.get("result") or {}
                out(SLASH_ERROR="", SLASH_TYPE=res.get("type", ""), SLASH_OUTPUT=str(res.get("output", ""))[:200])
            if a.get("slash_wait"):
                # Keep the socket open while the server-fired turn runs; nothing here submits it.
                await until(lambda f: False, float(a["slash_wait"]))
    finally:
        await ws_cm.__aexit__(None, None, None)


def l0(a):
    """The frontdoor agent's L0 for *session*, and conversation recall of *canary* — the same two
    reads tests/memory-scope.sh's driver asserts on (/v3/conversation/query, conversation_search)."""
    sys.path.insert(0, os.path.join(HOME, "plugins"))
    from memory_tencentdb import MemoryTencentdbProvider

    team = os.environ.get("MEMORY_TENCENTDB_TEAM_ID", "opc")
    agent = os.environ.get("MEMORY_TENCENTDB_AGENT_ID", "agt-hermes-front-door")
    user = os.environ.get("MEMORY_TENCENTDB_USER_ID") or "default"
    session, canary = a["session"], a["canary"]
    p = MemoryTencentdbProvider()
    p.initialize("webapp-gate-reader-%d" % os.getpid())
    for _ in range(60):
        if p._client is not None:
            break
        time.sleep(1)

    def read():
        try:
            q = p._client._post("/v3/conversation/query", {
                "team_id": team, "agent_id": agent, "user_id": user, "session_id": session, "limit": 50})
            msgs = (q.get("data", {}) or {}).get("messages", [])
        except Exception:
            msgs = None
        try:
            hit = canary in (p.handle_tool_call("memory_tencentdb_conversation_search",
                                                {"query": canary, "limit": 5}) or "")
        except Exception:
            hit = False
        return msgs, hit

    deadline = time.time() + float(a.get("wait", 60))
    msgs, hit = read()
    if a.get("expect") == "present":
        while not (msgs and any(canary in (m.get("content") or "") for m in msgs)) and time.time() < deadline:
            time.sleep(5)
            msgs, hit = read()
    else:
        # Absence is only meaningful after capture had time to land.
        time.sleep(max(0.0, deadline - time.time()))
        msgs, hit = read()
    out(L0_OK=msgs is not None, L0_COUNT=len(msgs or []),
        L0_HAS_CANARY=any(canary in (m.get("content") or "") for m in (msgs or [])), SEARCH_HIT=hit,
        AGENT=agent, USER_SET=user != "default")
    p.shutdown()


def msgs(a):
    """Messages of *session* in the frontdoor's state.db whose content contains *like*."""
    import sqlite3
    db = sqlite3.connect("file:%s?mode=ro" % os.path.join(HOME, "state.db"), uri=True, timeout=10)
    try:
        rows = db.execute("select role, content from messages where session_id=? order by rowid",
                          (a["session"],)).fetchall()
    finally:
        db.close()
    out(MSG_TOTAL=len(rows),
        MSG_MATCH=sum(1 for role, content in rows if a["like"] in (content or "")),
        MSG_MATCH_USER=sum(1 for role, content in rows if role == "user" and a["like"] in (content or "")),
        MSG_LAST_ROLE=rows[-1][0] if rows else "")


def main():
    cmd, args = sys.argv[1], json.loads(sys.argv[2]) if len(sys.argv) > 2 else {}
    if cmd == "turn":
        asyncio.run(turn(args))
    elif cmd == "l0":
        l0(args)
    elif cmd == "msgs":
        msgs(args)
    else:
        sys.exit("unknown command " + cmd)


main()
