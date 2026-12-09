"""hermes-acp-memory-ingress.patch on the v1 tree: the admission contract survives the port.

Run by tests/hermes-patches.sh with the reference image's interpreter against the
patched source. Plain asserts; a non-zero exit is the failure signal.
"""
import inspect

from agent.memory_manager import MemoryManager
from gateway.session_cli_turn import _SUBMIT_FIELDS, admit_cli_turn
from persistence.core.errors import AuthorityRefusal

# The wire field is forwarded to admission like every other per-turn CLI field.
assert 'memory_ingress' in _SUBMIT_FIELDS, _SUBMIT_FIELDS

# Admission commits a snapshot of the per-block _meta list under cli_turn_v1.
assert admit_cli_turn({'memory_ingress': [{'buzz': {}}]}) == {'cli_turn_v1': {'memory_ingress': [{'buzz': {}}]}}
source = [{'buzz': {'memoryEvents': [{'content': 'before'}]}}]
committed = admit_cli_turn({'memory_ingress': source})['cli_turn_v1']['memory_ingress']
source[0]['buzz']['memoryEvents'][0]['content'] = 'after'
assert committed == [{'buzz': {'memoryEvents': [{'content': 'before'}]}}], 'admitted provenance is not a snapshot'

# Malformed provenance is refused with the bounded wire code, not committed.
for malformed in ('x', {}, [None], ['not-a-dict'], [{'n': float('nan')}], [{'o': object()}]):
    try:
        admit_cli_turn({'memory_ingress': malformed})
    except AuthorityRefusal as exc:
        assert exc.reason == 'invalid_params', (malformed, exc.reason)
    else:
        raise AssertionError(f'malformed memory_ingress admitted: {malformed!r}')

# The provider fan-out accepts the field, so the memory_tencentdb plugin can receive it.
assert 'memory_ingress' in inspect.signature(MemoryManager.sync_all).parameters

# Wire gate: only the verified same-user native transport may submit provenance.
# Called unbound on a minimal connection; nothing past payload construction runs.
from types import SimpleNamespace  # noqa: E402

from gateway.session_controls import AuthorityConnection  # noqa: E402


def connection(native_owner):
    return SimpleNamespace(subscriptions={'s'}, native_owner=native_owner, client=None, _identity={},
                           explicit_attachments_client=lambda: True)


ref = SimpleNamespace(session_id='s')
params = {'session_id': 's', 'text': 'hi', 'input_id': 'i', 'memory_ingress': [{'buzz': {}}]}
try:
    AuthorityConnection.submission(connection(False), ref, params)
except AuthorityRefusal as exc:
    assert exc.reason == 'permission_denied', exc.reason
else:
    raise AssertionError('public viewer accepted memory_ingress')
submission = AuthorityConnection.submission(connection(True), ref, params)
assert submission.payload['memory_ingress'] == [{'buzz': {}}], submission.payload
# A public viewer without the field is unaffected by the gate.
plain = {key: value for key, value in params.items() if key != 'memory_ingress'}
assert 'memory_ingress' not in AuthorityConnection.submission(connection(False), ref, plain).payload

print('ok    memory ingress admission contract')
