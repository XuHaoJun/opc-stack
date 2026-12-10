"""hermes_cli/opc_guards.py: the observer dashboard and the attach-only gateway client.

Run by tests/hermes-patches.sh with the reference image's interpreter against the
patched source, in an empty HERMES_HOME. Plain asserts; a non-zero exit is the
failure signal.

In OPC the Chief-of-Staff gateway is the one supervised owner of /opt/data. The
per-conversation `hermes acp` (OPC_HERMES_GATEWAY_ATTACH_ONLY=1) and the observer
dashboard (OPC_HERMES_DASHBOARD_OBSERVER=1) share that home and must never start
or host a second one: attach-only waits out a cold boot instead of spawning, and
the observer neither serves the embedded chat nor relays sessions.
"""
import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from types import SimpleNamespace

FLAGS = ('OPC_HERMES_GATEWAY_ATTACH_ONLY', 'OPC_HERMES_DASHBOARD_OBSERVER')
for flag in FLAGS:
    os.environ.pop(flag, None)

from hermes_cli import gateway_runtime as rt  # noqa: E402
from hermes_cli import opc_guards  # noqa: E402


def gateway_processes():
    """Command lines of every live `gateway run` process (the image has no pgrep)."""
    found = []
    for pid in os.listdir('/proc'):
        if not pid.isdigit():
            continue
        try:
            raw = Path('/proc', pid, 'cmdline').read_bytes()
        except OSError:
            continue
        cmd = raw.replace(b'\0', b' ').decode('utf-8', 'replace')
        if 'gateway run' in cmd:
            found.append(f'{pid}: {cmd}')
    return found


# --- default: no flag, upstream behaviour ------------------------------------
assert opc_guards.observer() is False
assert opc_guards.attach_only() is False
os.environ['OPC_HERMES_GATEWAY_ATTACH_ONLY'] = 'true'  # only the exact value "1" switches it on
os.environ['OPC_HERMES_DASHBOARD_OBSERVER'] = 'yes'
assert opc_guards.observer() is False and opc_guards.attach_only() is False
for flag in FLAGS:
    os.environ.pop(flag)

# --- attach_wait: a cold boot is waited out, never raced ---------------------
ENDPOINT = rt.GatewayEndpoint(profile_id='/opt/data', instance_id='i', authority_epoch=1, runtime_protocol=1,
                              api_origin='http://127.0.0.1:8642', supervisor='external',
                              capabilities=frozenset())
verdicts = [rt.GatewayDiscovery('starting'), rt.GatewayDiscovery('starting'),
            rt.GatewayDiscovery('ready', endpoint=ENDPOINT)]
calls = []
real_discover = rt.discover_gateway_endpoint


def scripted_discover(home, *, timeout=2.0):
    assert 0 < timeout <= 60, timeout
    calls.append(home)
    return verdicts[min(len(calls), len(verdicts)) - 1]


def forbidden(*_a, **_kw):
    raise AssertionError('attach-only took a replace/start path')


rt.discover_gateway_endpoint = scripted_discover
real_replace, real_upgrade = rt._observe_replacing_stale, rt._upgrade_sessions_only
rt._observe_replacing_stale = rt._upgrade_sessions_only = forbidden
try:
    found = opc_guards.attach_wait('/opt/data', 10.0)
    assert found.state == 'ready' and rt.attachable(found), found
    assert len(calls) == 3, calls

    # A pending owner that never becomes ready: the deadline is the verdict, still not a spawn.
    calls.clear()
    verdicts[:] = [rt.GatewayDiscovery('draining', reason_code='idle_exit')]
    started = time.monotonic()
    found = opc_guards.attach_wait('/opt/data', 1.0)
    assert found.state == 'draining' and time.monotonic() - started < 3, found
    assert len(calls) >= 2, calls

    # Cold boot under a supervisor: no lock yet reads `absent`, which is waited out too.
    calls.clear()
    verdicts[:] = [rt.GatewayDiscovery('absent'), rt.GatewayDiscovery('absent'),
                   rt.GatewayDiscovery('ready', endpoint=ENDPOINT)]
    found = opc_guards.attach_wait('/opt/data', 10.0)
    assert found.state == 'ready' and rt.attachable(found), found
    assert len(calls) == 3, calls

    # A gateway that never shows up: `absent` until the deadline, then that verdict.
    calls.clear()
    verdicts[:] = [rt.GatewayDiscovery('absent')]
    started = time.monotonic()
    found = opc_guards.attach_wait('/opt/data', 1.0)
    elapsed = time.monotonic() - started
    assert found.state == 'absent' and 0.9 <= elapsed < 3, (found, elapsed)
    assert len(calls) >= 2, calls

    # A final verdict (`inaccessible`, ...) ends the wait at once.
    for final in ('inaccessible', 'incompatible'):
        calls.clear()
        verdicts[:] = [rt.GatewayDiscovery(final, reason_code='x')]
        assert opc_guards.attach_wait('/opt/data', 10.0).state == final and len(calls) == 1, (final, calls)
finally:
    rt.discover_gateway_endpoint = real_discover
    rt._observe_replacing_stale, rt._upgrade_sessions_only = real_replace, real_upgrade

# --- ensure_gateway_runtime under attach-only: no gateway is ever spawned ----
home = Path(tempfile.mkdtemp(prefix='opc-guards-'))
home.chmod(0o700)
before = set(os.listdir(home))
assert not gateway_processes(), gateway_processes()
os.environ['OPC_HERMES_GATEWAY_ATTACH_ONLY'] = '1'
try:
    assert opc_guards.attach_only() is True
    started = time.monotonic()
    result = rt.ensure_gateway_runtime(home, timeout=1.0)
    elapsed = time.monotonic() - started
finally:
    os.environ.pop('OPC_HERMES_GATEWAY_ATTACH_ONLY')
assert elapsed <= 3.0, elapsed
assert rt.attachable(result) is False, result
time.sleep(0.5)  # a detached spawn would have registered by now
left = sorted(set(os.listdir(home)) - before)
assert not [n for n in left if 'lock' in n or n.endswith('.pid') or n.startswith('gateway')], left
assert not (home / 'gateway.lock').exists() and not (home / 'gateway.pid').exists()
assert not gateway_processes(), gateway_processes()

# --- attach-only refuses gateway owner commands ----------------------------
# hermes-dashboard sets the flag; its restart action (POST /api/gateway/restart) and its onboarding
# auto-restart spawn `hermes gateway restart`, which would start the chief's gateway inside the
# dashboard container (with the dashboard's env). Only status/list stay allowed.
from hermes_cli import gateway as gw  # noqa: E402

assert opc_guards.refuse_gateway_command('restart') is None  # no flag: upstream behaviour
ran = []
real_subcommands = dict(gw._GATEWAY_SUBCOMMANDS)
for key in list(gw._GATEWAY_SUBCOMMANDS):
    gw._GATEWAY_SUBCOMMANDS[key] = lambda args, key=key: ran.append(key)
os.environ['OPC_HERMES_GATEWAY_ATTACH_ONLY'] = '1'
try:
    for sub in ('status', 'list'):
        gw._gateway_command_inner(SimpleNamespace(gateway_command=sub))
    assert ran == ['status', 'list'], ran
    for sub in (None, 'run', 'start', 'restart', 'stop', 'install', 'uninstall', 'setup', 'migrate',
                'migrate-legacy'):
        try:
            gw._gateway_command_inner(SimpleNamespace(gateway_command=sub))
        except SystemExit as exc:
            assert exc.code == 1, (sub, exc.code)
        else:
            raise AssertionError(f'attach-only ran `gateway {sub}`')
    assert ran == ['status', 'list'], ran
finally:
    os.environ.pop('OPC_HERMES_GATEWAY_ATTACH_ONLY')
    gw._GATEWAY_SUBCOMMANDS.clear()
    gw._GATEWAY_SUBCOMMANDS.update(real_subcommands)

# The real CLI path the dashboard spawns: refused before anything runs, nothing left in the home.
home = Path(tempfile.mkdtemp(prefix='opc-guards-cli-'))
home.chmod(0o700)
env = dict(os.environ, OPC_HERMES_GATEWAY_ATTACH_ONLY='1', HERMES_HOME=str(home))
out = subprocess.run([sys.executable, '-c', 'import sys; from hermes_cli.main import main; sys.exit(main())',
                      'gateway', 'restart', '--interrupt'],
                     env=env, capture_output=True, text=True, timeout=120)
assert out.returncode == 1 and 'attach-only' in out.stderr, (out.returncode, out.stdout[-2000:], out.stderr[-4000:])
assert not [n for n in os.listdir(home) if 'lock' in n or n.endswith('.pid') or n.startswith('gateway')], \
    os.listdir(home)
assert not gateway_processes(), gateway_processes()

# --- observer dashboard: a fresh import with the flag set --------------------
probe = r'''
import os
from types import SimpleNamespace
from hermes_cli import opc_guards
assert opc_guards.observer() is True
from hermes_cli import web_server
assert web_server._DASHBOARD_EMBEDDED_CHAT_ENABLED is False, web_server._DASHBOARD_EMBEDDED_CHAT_ENABLED
from hermes_cli.web_server_session_relay import start_session_relay
app = SimpleNamespace(state=SimpleNamespace(session_authority=None, gateway_runner=None))
assert start_session_relay(app) is None
assert not hasattr(app.state, 'session_relay'), 'observer built a relay'
print('observer-ok')
'''
env = dict(os.environ, OPC_HERMES_DASHBOARD_OBSERVER='1')
out = subprocess.run([sys.executable, '-I', '-c', probe], env=env, capture_output=True, text=True, timeout=120)
assert out.returncode == 0 and 'observer-ok' in out.stdout, (out.returncode, out.stdout[-2000:], out.stderr[-4000:])

# Same import without the flag: the embedded chat stays on (upstream default).
probe_default = r'''
from hermes_cli import web_server
assert web_server._DASHBOARD_EMBEDDED_CHAT_ENABLED is True
print('default-ok')
'''
env = {k: v for k, v in os.environ.items() if k not in FLAGS}
out = subprocess.run([sys.executable, '-I', '-c', probe_default], env=env, capture_output=True, text=True,
                     timeout=120)
assert out.returncode == 0 and 'default-ok' in out.stdout, (out.returncode, out.stdout[-2000:], out.stderr[-4000:])
assert not gateway_processes(), gateway_processes()
