#!/usr/bin/env python3
"""Exercise patched startup in a disposable image; no network or persistent volumes."""
import os
from pathlib import Path
import subprocess


SCENARIO = r'''
import os
from pathlib import Path
import subprocess
import tempfile
import time

import hermes_yaml
from agent.secret_scope import get_secret, load_env_file, reset_secret_scope, set_secret_scope

for target, source in SOURCES.items():
    path = Path(target)
    path.write_text(source)
    path.chmod(0o755)
# Isolate unrelated external provisioning, not the model or credential code.
for name, function in [('opc-nix-seed.sh', 'opc_nix_seed'),
                       ('opc-mise-seed.sh', 'opc_mise_seed'),
                       ('opc-gh-seed.sh', 'opc_gh_seed')]:
    Path('/usr/local/bin', name).write_text(function + '() { :; }\n')
dispatch = Path('/opt/hermes/docker/entrypoint-dispatch.sh')
# Marks that the entrypoint reached upstream's dispatch (whose stage2 hook copies
# cli-config.yaml.example into a home with no config.yaml).
dispatch.write_text('#!/bin/sh\n: > "$HERMES_HOME/.dispatch-reached"\nexit 0\n')
dispatch.chmod(0o755)
Path('/keys').mkdir(exist_ok=True)
for name in ('paperclip-api.key', 'tencentdb-admin-user-id', 'scientist.nsec'):
    Path('/keys', name).write_text('fixture-only-nonproduction-value')

with tempfile.TemporaryDirectory(prefix='opc-startup-regression-') as directory:
    root = Path(directory)
    root.chmod(0o755)

    def boot(home, command, model, key, base, expect_rc=0, **extra):
        home.mkdir(exist_ok=True)
        env = dict(os.environ, HERMES_HOME=str(home), OPENAI_MODEL=model,
                   OPENAI_API_KEY=key, OPENAI_BASE_URL=base,
                   HERMES_SCIENTIST_API_KEY='fixture-listener-key-123456', **extra)
        result = subprocess.run(['/usr/local/bin/hermes-entrypoint.sh', command], env=env,
                                capture_output=True, text=True, timeout=90)
        assert result.returncode == expect_rc, (result.returncode, result.stdout, result.stderr)
        return result

    front = root / 'frontdoor'
    front.mkdir()
    (front / 'config.yaml').write_text('_config_version: 52\nmodel:\n  provider: custom\n'
        '  api_key: ${OPENAI_API_KEY}\n  default: frontdoor-only-model\n'
        '  base_url: https://old.invalid/v1\n')
    (front / '.opc-model-seed').write_text('default=frontdoor-only-model\n'
                                         'base_url=https://old.invalid/v1\n')
    boot(front, 'dashboard', 'shared-model', 'fixture-stack-key', 'https://new.invalid/v1')
    model = hermes_yaml.safe_load((front / 'config.yaml').read_text())['model']
    assert model['default'] == 'frontdoor-only-model', model
    assert model['base_url'] == 'https://old.invalid/v1', model
    assert not (front / '.env').exists()
    print('PASS dashboard preserves frontdoor model, endpoint and scoped credentials')

    empty = root / 'empty-frontdoor'
    result = boot(empty, 'dashboard', 'shared-model', 'fixture-stack-key', 'https://new.invalid/v1',
                  expect_rc=1, OPC_DASHBOARD_HOME_WAIT_S='2')
    assert not (empty / 'config.yaml').exists()
    print('PASS dashboard does not claim fresh frontdoor model ownership')
    # Clean install: the dashboard boots during the frontdoor's first-boot mise
    # install. Reaching dispatch with no config.yaml lets stage2 seed the upstream
    # template, and the frontdoor then skips its own seed (no memory provider,
    # template model). The dashboard must wait for the owner, never dispatch first.
    assert not (empty / '.dispatch-reached').exists(), result.stdout
    assert 'still missing' in result.stderr, result.stderr
    print('PASS dashboard never dispatches (upstream template seed) into an unseeded frontdoor home')
    late = root / 'late-frontdoor'
    late.mkdir()
    waiter = subprocess.Popen(['/usr/local/bin/hermes-entrypoint.sh', 'dashboard'],
        env=dict(os.environ, HERMES_HOME=str(late), OPENAI_MODEL='shared-model',
                 OPENAI_API_KEY='fixture-stack-key', OPENAI_BASE_URL='https://new.invalid/v1',
                 OPC_DASHBOARD_HOME_WAIT_S='60'),
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    time.sleep(3)
    assert waiter.poll() is None and not (late / '.dispatch-reached').exists()
    owner_seed = '_config_version: 57\nmemory:\n  provider: memory_tencentdb\n'
    (late / 'config.yaml').write_text(owner_seed)
    out, err = waiter.communicate(timeout=60)
    assert waiter.returncode == 0, (out, err)
    assert (late / '.dispatch-reached').exists(), (out, err)
    assert 'memory_tencentdb' in (late / 'config.yaml').read_text()
    print('PASS dashboard dispatches once the frontdoor has seeded its config.yaml')

    gateway = root / 'gateway'
    boot(gateway, 'gateway', '@cf/meta/llama-3.1-8b-instruct',
         'old-fixture-model-key', 'https://old.invalid/v1')
    homes = (gateway, gateway / 'profiles/agt-scientist')
    for home in homes:
        model = hermes_yaml.safe_load((home / 'config.yaml').read_text())['model']
        assert model['default'] == '@cf/meta/llama-3.1-8b-instruct', model
    boot(gateway, 'gateway', 'new-fixture-model', 'new-fixture-model-key', 'https://new.invalid/v1')
    for home in homes:
        model = hermes_yaml.safe_load((home / 'config.yaml').read_text())['model']
        assert model['default'] == 'new-fixture-model', model
        assert model['base_url'] == 'https://new.invalid/v1', model
        token = set_secret_scope(load_env_file(home / '.env'))
        try:
            assert get_secret('OPENAI_API_KEY') == 'new-fixture-model-key'
        finally:
            reset_secret_scope(token)
    print('PASS default and expert endpoint/model/key cut over together')

    envpath = homes[1] / '.env'
    envpath.write_text(envpath.read_text().replace('new-fixture-model-key', 'operator-fixture-key'))
    boot(gateway, 'gateway', 'third-fixture-model', 'third-fixture-key', 'https://third.invalid/v1')
    model = hermes_yaml.safe_load((homes[1] / 'config.yaml').read_text())['model']
    assert model['default'] == 'new-fixture-model', model
    assert model['base_url'] == 'https://new.invalid/v1', model
    assert load_env_file(envpath)['OPENAI_API_KEY'] == 'operator-fixture-key'
    print('PASS operator key prevents endpoint cutover and is preserved')

    default_env = gateway / '.env'
    default_env.write_text(default_env.read_text().replace(
        'https://third.invalid/v1', 'https://operator.invalid/v1'))
    boot(gateway, 'gateway', 'fourth-model', 'fourth-key', 'https://fourth.invalid/v1')
    model = hermes_yaml.safe_load((gateway / 'config.yaml').read_text())['model']
    assert model['base_url'] == 'https://third.invalid/v1', model
    assert model['default'] == 'third-fixture-model', model
    assert load_env_file(default_env)['OPENAI_API_KEY'] == 'third-fixture-key'
    assert load_env_file(default_env)['OPENAI_BASE_URL'] == 'https://operator.invalid/v1'
    print('PASS operator endpoint blocks key rotation before publishing a mixed pair')

    # Upstream migrates only $HERMES_HOME/config.yaml at boot and a profile's file only when the
    # profile is created; the entrypoint migrates existing expert profiles itself.
    profile_cfg = homes[1] / 'config.yaml'
    profile_cfg.write_text(profile_cfg.read_text().replace('_config_version: 57', '_config_version: 52'))
    assert '_config_version: 52' in profile_cfg.read_text()
    result = boot(gateway, 'gateway', 'fourth-model', 'fourth-key', 'https://fourth.invalid/v1')
    assert hermes_yaml.safe_load(profile_cfg.read_text())['_config_version'] == 57, result.stdout + result.stderr
    assert 'config-migration' not in result.stderr, result.stderr
    assert hermes_yaml.safe_load(profile_cfg.read_text())['platforms']['api_server']['enabled'] is False
    print('PASS an existing expert profile config.yaml is migrated to the current schema at boot')
'''


def main():
    repo = Path(__file__).resolve().parents[1]
    # OPC_HERMES_IMAGE names an image directly (e.g. a side build), without asking compose.
    image = os.environ.get('OPC_HERMES_IMAGE') or subprocess.check_output(
        ['docker', 'compose', 'images', '-q', 'hermes'], cwd=repo, text=True).strip()
    if not image:
        raise SystemExit('Build the Hermes image before running this gate.')
    sources = {
        '/usr/local/bin/hermes-entrypoint.sh': (repo / 'patches/hermes/hermes-entrypoint.sh').read_text(),
        '/usr/local/bin/opc-model-seed.sh': (repo / 'patches/hermes/opc-model-seed.sh').read_text(),
        '/usr/local/lib/opc-default-env.py': (repo / 'patches/hermes/opc-default-env.py').read_text(),
    }
    subprocess.run(['docker', 'run', '--rm', '--network', 'none', '--user', '0',
                    '--entrypoint', '/opt/hermes/.venv/bin/python', image,
                    '-c', 'SOURCES = ' + repr(sources) + '\n' + SCENARIO],
                   cwd=repo, check=True, timeout=240)


if __name__ == '__main__':
    main()
