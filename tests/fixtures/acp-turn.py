#!/usr/bin/env python3
"""One Buzz-shaped ACP turn against the DEPLOYED frontdoor, the way buzz-acp drives it.

    python3 acp-turn.py <hermes-binary> '<prompt>' [timeout-seconds]

Runs inside the frontdoor container. buzz-acp spawns `/usr/local/libexec/hermes acp` as root
(the wrapper drops to uid 10000 and marks the client attach-only), speaks ACP over stdio, and the
turn runs in the resident gateway. This does exactly that and prints KEY=value lines:
STOP (stop reason), STREAM_CHARS (streamed reply text), SESSION (ACP session id), ELAPSED, ERROR.
Same round trip as tests/memory-scope.sh's acp_reply, but through the wrapper, so an
attach-only regression (the client starting its own gateway) is visible to the caller.
"""
import asyncio
import sys
import time

from acp.client.connection import ClientSideConnection
from acp.meta import PROTOCOL_VERSION
from acp.schema import (
    ClientCapabilities,
    DeniedOutcome,
    ReadTextFileResponse,
    RequestPermissionResponse,
    TextContentBlock,
    WriteTextFileResponse,
)

BINARY, PROMPT = sys.argv[1], sys.argv[2]
TIMEOUT = float(sys.argv[3]) if len(sys.argv) > 3 else 540
chunks = []


class Client:
    def on_connect(self, conn):
        pass

    async def session_update(self, session_id, update, **kw):
        if str(getattr(update, "session_update", "")) == "agent_message_chunk":
            c = getattr(update, "content", None)
            for b in (c if isinstance(c, list) else [c]):
                t = getattr(b, "text", "")
                if t:
                    chunks.append(t)

    async def request_permission(self, session_id, **kw):
        return RequestPermissionResponse(outcome=DeniedOutcome(outcome="denied"))

    async def read_text_file(self, session_id, path, **kw):
        return ReadTextFileResponse(content="")

    async def write_text_file(self, session_id, path, content, **kw):
        return WriteTextFileResponse()


async def go():
    proc = await asyncio.create_subprocess_exec(
        BINARY, "acp", stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.DEVNULL)
    sid, stop = "", "?"
    try:
        cli = ClientSideConnection(Client(), proc.stdin, proc.stdout)
        await asyncio.wait_for(cli.initialize(protocol_version=PROTOCOL_VERSION,
                                              client_capabilities=ClientCapabilities()), timeout=120)
        sess = await asyncio.wait_for(cli.new_session(cwd="/tmp"), timeout=120)
        sid = getattr(sess, "session_id", "")
        resp = await asyncio.wait_for(cli.prompt(prompt=[TextContentBlock(type="text", text=PROMPT)],
                                                 session_id=sid), timeout=TIMEOUT)
        stop = str(getattr(resp, "stop_reason", "?"))
        for _ in range(20):
            if "".join(chunks).strip():
                break
            await asyncio.sleep(1)
        return sid, stop
    finally:
        for step in (lambda: proc.stdin.close(), lambda: proc.terminate()):
            try:
                step()
            except Exception:
                pass
        try:
            await asyncio.wait_for(proc.wait(), timeout=15)
        except Exception:
            pass


t0 = time.time()
err = ""
sid = stop = ""
try:
    sid, stop = asyncio.run(go())
except Exception as exc:  # reported, never raised: the shell asserts
    err = "%s: %s" % (type(exc).__name__, str(exc)[:200])
print("STOP=%s" % stop)
print("STREAM_CHARS=%d" % len("".join(chunks)))
print("SESSION=%s" % sid)
print("ELAPSED=%d" % int(time.time() - t0))
print("ERROR=%s" % err.replace("\n", " "))
