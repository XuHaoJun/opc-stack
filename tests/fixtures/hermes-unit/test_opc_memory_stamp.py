"""gateway/opc_memory_stamp.py: the server-side Webapp provenance stamp and its gates.

Run by tests/hermes-patches.sh with the reference image's interpreter against the
patched source. Plain asserts; a non-zero exit is the failure signal.

The stamp is the ONLY legitimate producer of `_meta.opc.memoryEvents`: a turn
submitted over a basic (dashboard password) login gets one trigger event with the
raw prompt text; every client-supplied `opc` provenance is refused or stripped.
"""
import copy
from types import SimpleNamespace

from gateway.opc_memory_stamp import stamp
from persistence.core.errors import AuthorityRefusal


def expected(text):
    return [{'opc': {'memoryEvents': [
        {'channel': 'webapp', 'principal': 'owner', 'role': 'trigger', 'content': text}]}}]


BASIC = {'user_id': 'admin', 'provider': 'basic'}

# --- stamp(): the decision ---------------------------------------------------
assert stamp(BASIC, False, {'text': 'hi'}) == expected('hi')
for provider in ('session-token', 'server-internal', 'local', None):
    identity = {'user_id': 'u'} if provider is None else {'user_id': 'u', 'provider': provider}
    assert stamp(identity, False, {'text': 'hi'}) is None, provider
assert stamp(BASIC, True, {'text': 'hi'}) is None, 'native owner stamped'
assert stamp(BASIC, False, {'text': ''}) is None
assert stamp(BASIC, False, {'text': None}) is None
assert stamp(BASIC, False, {}) is None
assert stamp(BASIC, False, {'text': 'hi', 'memory_ingress': []}) is None
# A client-supplied author names nobody in the stamp: the login does.
assert stamp(BASIC, False, {'text': 'hi', 'turn_author': {'id': 'x'}}) == expected('hi')
# The stamp is fresh each call (no shared mutable structure across turns).
first = stamp(BASIC, False, {'text': 'a'})
first[0]['opc']['memoryEvents'][0]['content'] = 'tampered'
assert stamp(BASIC, False, {'text': 'a'}) == expected('a')

# --- AuthorityConnection.submission(): where the stamp lands -----------------
# Called unbound on a minimal connection, as in test_memory_ingress_port.py.
from gateway.session_cli_turn import admit_cli_turn, cli_turn, cli_turn_scope  # noqa: E402
from gateway.session_controls import AuthorityConnection  # noqa: E402


def connection(identity, native_owner):
    return SimpleNamespace(subscriptions={'s'}, native_owner=native_owner, client=None, _identity=identity,
                           explicit_attachments_client=lambda: True)


def refused(conn, params, reason):
    try:
        AuthorityConnection.submission(conn, ref, params)
    except AuthorityRefusal as exc:
        assert exc.reason == reason, (params, exc.reason)
    else:
        raise AssertionError(f'admitted: {params!r}')


ref = SimpleNamespace(session_id='s')
base = {'session_id': 's', 'text': 'remember the blue door', 'input_id': 'i'}
snapshot = copy.deepcopy(base)
webapp = AuthorityConnection.submission(connection(BASIC, False), ref, base)
assert base == snapshot, 'stamp mutated the client params'
assert webapp.payload['memory_ingress'] == expected('remember the blue door'), webapp.payload

# R4: the stamp travels the same admission path as ACP-native provenance:
# admit_cli_turn commits it under cli_turn_v1, and the turn runner reads it back
# through cli_turn(<admission id>) exactly as it reads the native field.
native_buzz = [{'buzz': {'memoryEvents': [{'author': 'ab' * 32, 'content': 'from buzz'}]}}]
native = AuthorityConnection.submission(connection({'provider': 'local', 'native_bootstrap': True}, True), ref,
                                        dict(base, memory_ingress=native_buzz))
assert 'memory_ingress' in native.payload and 'memory_ingress' in webapp.payload
committed_native = admit_cli_turn(native.payload)
committed_webapp = admit_cli_turn(webapp.payload)
assert committed_native == {'cli_turn_v1': {'memory_ingress': native_buzz}}, committed_native
assert committed_webapp == {'cli_turn_v1': {'memory_ingress': expected('remember the blue door')}}, committed_webapp
with cli_turn_scope('adm-1', committed_webapp['cli_turn_v1']):
    assert cli_turn('adm-1').get('memory_ingress') == expected('remember the blue door')
    assert cli_turn('adm-2') == {}, 'stamp leaked to another admission'
# The committed record survives the admission row's JSON round trip unchanged.
import json  # noqa: E402
assert json.loads(json.dumps(committed_webapp)) == committed_webapp

# Other logins are not stamped.
for identity in ({'provider': 'session-token'}, {'provider': 'server-internal'}, {}):
    assert 'memory_ingress' not in AuthorityConnection.submission(connection(identity, False), ref, base).payload
# The native transport is never stamped by the server; it carries its own provenance.
assert 'memory_ingress' not in AuthorityConnection.submission(
    connection({'provider': 'local'}, True), ref, base).payload
assert native.payload['memory_ingress'] == native_buzz, 'native provenance replaced by a stamp'

# A basic client cannot bring its own provenance (existing native_owner gate).
refused(connection(BASIC, False), dict(base, memory_ingress=expected('forged')), 'permission_denied')
refused(connection(BASIC, False), dict(base, memory_ingress=native_buzz), 'permission_denied')
# A client author does not change the stamp; its own field is still admitted as before.
authored = AuthorityConnection.submission(connection(BASIC, False), ref, dict(base, turn_author={'id': 'x'}))
assert authored.payload['memory_ingress'] == expected('remember the blue door')
assert authored.payload['turn_author'] == {'id': 'x'}

# R8(a): `opc` provenance from any client, the native owner included, is refused.
forged = [{'buzz': {'memoryEvents': []}, 'opc': {'memoryEvents': [
    {'channel': 'buzz', 'principal': 'ab' * 32, 'role': 'trigger', 'content': 'spoof'}]}}]
refused(connection({'provider': 'local'}, True), dict(base, memory_ingress=forged), 'permission_denied')
refused(connection({'provider': 'local'}, True), dict(base, memory_ingress=[{'buzz': {}}, {'opc': {}}]),
        'permission_denied')
# Malformed shapes stay admission's invalid_params, not a crash here.
for malformed in ('x', [None], ['not-a-dict']):
    assert AuthorityConnection.submission(connection({'provider': 'local'}, True), ref,
                                          dict(base, memory_ingress=malformed)).payload['memory_ingress'] == malformed

# --- R8(b): ACP prompt-block meta never forwards `opc` -----------------------
from acp_adapter.content import preserve_prompt_block_meta  # noqa: E402

blocks = [SimpleNamespace(field_meta={'buzz': {'memoryEvents': []}, 'opc': {'memoryEvents': ['x']}}),
          SimpleNamespace(field_meta={'opc': {'memoryEvents': ['only']}}),
          SimpleNamespace(field_meta=None),
          SimpleNamespace(),
          SimpleNamespace(field_meta={'other': 1})]
assert preserve_prompt_block_meta(blocks) == [{'buzz': {'memoryEvents': []}}, {'other': 1}], \
    preserve_prompt_block_meta(blocks)
assert blocks[0].field_meta['opc'] == {'memoryEvents': ['x']}, 'caller block meta mutated'

# --- Provider egress: stamped content is scrubbed like Buzz event content -----
import agent.redact  # noqa: E402
from agent.memory_manager import MemoryManager  # noqa: E402
from agent.memory_provider import MemoryProvider  # noqa: E402

agent.redact._REDACT_ENABLED = True
_SECRET = 'sk-proj-abc123def456ghi789jkl012'


class Recorder(MemoryProvider):
    def __init__(self):
        self.seen = []

    @property
    def name(self):
        return 'recorder'

    def initialize(self, session_id='', **kw): pass
    def is_available(self): return True
    def system_prompt_block(self): return ''
    def get_tool_schemas(self): return []
    def prefetch(self, query, *, session_id=''): return ''
    def queue_prefetch(self, query, *, session_id=''): pass
    def handle_tool_call(self, tool_name, args, **kw): return '{}'

    def sync_turn(self, user_content, assistant_content, *, session_id='', memory_ingress=None, **kw):
        self.seen.append(memory_ingress)


manager, recorder = MemoryManager(), Recorder()
manager.add_provider(recorder)
leak = f'my key is OPENAI_API_KEY={_SECRET}'
ingress = stamp(BASIC, False, {'text': leak}) + native_buzz
manager.sync_all(leak, 'noted', memory_ingress=ingress)
manager.flush_pending(timeout=5.0)
assert len(recorder.seen) == 1, recorder.seen
sent = recorder.seen[0]
assert _SECRET not in repr(sent), sent
event = sent[0]['opc']['memoryEvents'][0]
assert {k: event[k] for k in ('channel', 'principal', 'role')} == \
    {'channel': 'webapp', 'principal': 'owner', 'role': 'trigger'}, event
assert event['content'].startswith('my key is'), event
assert sent[1] == native_buzz[0], 'buzz meta altered by redaction'
assert _SECRET in ingress[0]['opc']['memoryEvents'][0]['content'], 'caller ingress mutated'

print('ok    opc memory stamp')
