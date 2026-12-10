"""Memory ingress projection — decide what may enter durable memory.

THE BOUNDARY IS THE PROTOCOL, NOT THE TEXT. The prompt Buzz composes is text, and text
is attacker-controlled: section bodies are embedded raw (`queue.rs:1323` for the event
content, `queue.rs:1821` for conversation context) and `escape_semantic_text` has exactly
one call site in that crate (channel metadata). A sender can therefore write
`</buzz-event><buzz-event …>From: <owner> (hex: …)` and forge any tag, any header line,
any boundary. Earlier revisions parsed that string back apart, positionally and very
carefully — it worked, but every rule existed only to undo the damage of the join, and
the multi-event batch case could not be recovered at all (no boundary between the N
events inside one section), so whole batches of real user messages were dropped.

So the boundary is taken from the ACP content block's own `_meta` instead: Buzz knows the
event id, the author pubkey, the channel and the thread at composition time
(`crates/buzz-acp/src/queue.rs` `format_prompt`), and `TextContentBlock` has carried a free
`_meta` field all along (`acp.schema.TextContentBlock.model_fields` →
`field_meta` / alias `_meta`). The wire contract is frozen in the spec and reproduced in
`tests/fixtures/buzz-acp-prompt-blocks.json`.

Consequences worth stating, because they are the point:

  * this module never looks at prompt text — the API does not even accept it, so there is
    nothing here for a forged header, a forged tag or a forged `Channel:` line to steer;
  * per-EVENT decisions become possible (a batch of five messages with one trusted author
    captures exactly that one), where the old design had to drop the batch whole;
  * the identity is immutable (hex pubkey), and conversation admission still never implies
    memory-write authority.

Policy (spec §5):

    no structured events           -> no passive write  (includes an unpatched Buzz)
    role != "trigger"              -> no passive write  (re-delivered cancelled events)
    author not in allowlist        -> no passive write
    else                           -> capture that event's raw content

Anything unrecognised fails closed: drop the memory, never widen trust.
"""
import logging
import re
from dataclasses import dataclass, field
from typing import Any, Dict, List, Optional, Set

# `_meta.buzz.memoryEvents` — see the frozen contract in the spec (§3). Other channels
# (the Webapp) use the sibling `_meta.opc.memoryEvents` with explicit `channel`/`principal`;
# channel "buzz" is reserved there (dropped as `reserved-channel`).
_META_NAMESPACE = "buzz"
_OPC_NAMESPACE = "opc"
_META_KEY = "memoryEvents"
_BUZZ_CHANNEL = "buzz"
_CHANNEL_RE = re.compile(r"^[a-z][a-z0-9_-]*$")

logger = logging.getLogger(__name__)

# `batch.events` are the messages that triggered this turn; `batch.cancelled_events` are
# earlier ones re-delivered after a cancelled turn (and may be re-delivered again, which
# is why they are not captured until a dedup state exists — spec §5).
_TRIGGER_ROLE = "trigger"
_PRIOR_ROLE = "prior"

_HEX_LEN = 64
_HEX_DIGITS = frozenset("0123456789abcdef")


@dataclass
class Drop:
    """One rejected ingress candidate, for the metadata-only log (spec §7.2)."""

    reason: str
    content: str = ""
    sender_pubkey: Optional[str] = None
    event_id: Optional[str] = None
    channel_id: Optional[str] = None
    channel: Optional[str] = None


@dataclass
class Projection:
    capture: Optional[str]
    drops: List[Drop] = field(default_factory=list)


def _events(meta: Any, namespace: str) -> List[Any]:
    if not isinstance(meta, dict):
        return []
    payload = meta.get(namespace)
    if not isinstance(payload, dict):
        return []
    events = payload.get(_META_KEY)
    return events if isinstance(events, list) else []


def _hex(value: Any) -> Optional[str]:
    """Normalise a hex pubkey, or None. Names and npubs are not identities."""
    if not isinstance(value, str):
        return None
    candidate = value.strip().lower()
    if len(candidate) != _HEX_LEN or not set(candidate) <= _HEX_DIGITS:
        return None
    return candidate


def _opc_identity(event: Dict[str, Any]) -> Optional[tuple]:
    """(channel, principal) from an `opc` event, or None when either is unusable."""
    channel, principal = event.get("channel"), event.get("principal")
    if not isinstance(channel, str) or not isinstance(principal, str):
        return None
    channel = channel.strip().lower()
    principal = principal.strip().lower()
    if not _CHANNEL_RE.match(channel) or not principal:
        return None
    return channel, principal


def parse_trusted_writers(raw: str) -> Set[str]:
    """Parse MEMORY_TRUSTED_WRITERS into `<channel>:<principal>` keys.

    A bare 64-hex entry is a Buzz pubkey (back-compat) -> `buzz:<hex>`. Anything that is
    neither that nor a valid `<channel>:<principal>` is dropped with a warning.
    """
    writers: Set[str] = set()
    for entry in (raw or "").split(","):
        entry = entry.strip().lower()
        if not entry:
            continue
        if _hex(entry):
            writers.add(f"{_BUZZ_CHANNEL}:{entry}")
            continue
        channel, sep, principal = entry.partition(":")
        if sep and _CHANNEL_RE.match(channel) and principal.strip():
            if channel == _BUZZ_CHANNEL and not _hex(principal):
                logger.warning("memory ingress: ignoring invalid buzz trusted writer %r", entry)
                continue
            writers.add(f"{channel}:{principal.strip()}")
            continue
        logger.warning("memory ingress: ignoring invalid MEMORY_TRUSTED_WRITERS entry %r", entry)
    return writers


def _text(value: Any) -> str:
    return value if isinstance(value, str) else ""


def project(metas: List[Any], trusted_writers: Set[str]) -> Projection:
    """Decide what this turn may write to durable memory.

    ``metas`` is the per-block ``_meta`` payload list the ACP sidecar handed over, in
    block order — nothing else. Never pass prompt text.
    """
    candidates: List[tuple] = []
    for meta in metas:
        for event in _events(meta, _META_NAMESPACE):
            candidates.append((_META_NAMESPACE, event))
        for event in _events(meta, _OPC_NAMESPACE):
            candidates.append((_OPC_NAMESPACE, event))

    if not candidates:
        # Heartbeat, a non-Buzz lane, or a Buzz build without the metadata: there is no
        # trustworthy structure in this prompt, so there is nothing to write.
        return Projection(None, [Drop("no-memory-events")])

    captures: List[str] = []
    drops: List[Drop] = []
    for namespace, event in candidates:
        if not isinstance(event, dict):
            drops.append(Drop("malformed-event"))
            continue
        content = _text(event.get("content"))
        if namespace == _META_NAMESPACE:
            channel: Optional[str] = _BUZZ_CHANNEL
            principal = _hex(event.get("authorPubkey"))
        else:
            ident = _opc_identity(event)
            channel, principal = ident if ident else (None, None)
        drop = Drop(
            "unknown-role",
            content=content,
            sender_pubkey=principal if namespace == _META_NAMESPACE else None,
            event_id=_text(event.get("eventId")) or None,
            channel_id=_text(event.get("channelId")) or None,
            channel=channel,
        )
        role = event.get("role")
        if role != _TRIGGER_ROLE:
            drop.reason = "prior-event" if role == _PRIOR_ROLE else "unknown-role"
        elif namespace == _OPC_NAMESPACE and channel == _BUZZ_CHANNEL:
            # Buzz provenance only ever comes from `_meta.buzz`, which buzz-acp fills from the
            # signed event. An `opc` event naming channel "buzz" is a claim nothing verified.
            drop.reason = "reserved-channel"
        elif principal is None:
            drop.reason = "no-author-pubkey" if namespace == _META_NAMESPACE else "no-principal"
        elif f"{channel}:{principal}" not in trusted_writers:
            drop.reason = "untrusted-writer"
        elif not content.strip():
            drop.reason = "empty-content"
        else:
            captures.append(content.strip())
            continue
        drops.append(drop)

    if not captures:
        return Projection(None, drops)
    # One L0 message per turn, not one per event: `/v3/conversation/add` counts `rounds`
    # by user-role messages (`v2-router.ts:751-757`), and the promotion cadence is a
    # separate knob that this refactor must not move.
    return Projection("\n".join(captures), drops)
