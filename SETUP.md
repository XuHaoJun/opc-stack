# OPC Stack — Setup Guide

Buzz (conversation) + Hermes (agent runtime) + Paperclip (work control plane)
+ TencentDB-Agent-Memory (agent memory), all in one docker compose stack.
Hermes Kanban is disabled on both Hermes surfaces (Paperclip is the canonical
work plane), matching docs/nodalis-prd-v10.md.

The repo is portable: `upstream/` holds the four projects as git submodules
pinned to release tags; `patches/` holds every local customization
(custom Dockerfiles, entrypoints, bootstrap scripts). Nothing else is
touched — upgrading is a tag checkout + rebuild.

## Quickstart (new machine)

```bash
git clone <this-repo-url> opc-stack && cd opc-stack
git submodule update --init --recursive
cp .env.example .env
# edit .env: fill in OPENAI_API_KEY (OpenCode Go — one key for the stack),
#            and BUZZ_RELAY_URL — REQUIRED: change it from the ws://localhost:3000
#            default to this machine's LAN/tailnet IP (e.g. ws://192.168.1.10:3000).
#            The hermes container (expert agents) does not share the relay's
#            network namespace, so the localhost default points at itself there
#            and their Buzz posts go nowhere; separately, the relay binds ONE
#            canonical host and rejects any other host SILENTLY (invariant 1 —
#            one canonical Buzz host = one community, enforced by NIP-42/98
#            signature verification), so this is not just a device-access nice-to-have
scripts/setup.sh          # same as: submodule init + prepare + up -d --build
tests/connectivity.sh
```

`scripts/setup.sh` is idempotent — safe to re-run any time. It applies the
patches (copies `patches/<proj>/` onto `upstream/<proj>/opc/`), builds all
images, and brings the stack up. `tests/connectivity.sh` probes every
service endpoint and the frontdoor→relay link without ever calling an LLM.

> Note: after `docker compose down -v`, relay/agent keys, community,
> tencentdb admin, and paperclip bootstrap are *intended* to be recreated
> automatically by the one-shot bootstrap containers, with no manual signing
> on a fresh install.
>
> **Evidence level: statically audited, not rehearsed.** `tests/audit-bootstrap.sh`
> checks that every piece of that state has an unattended, idempotent producer
> declared in `docker-compose.yml` or an entrypoint, and that nothing races it.
> It is a grep suite over the source, not a run. The rehearsal that would
> actually prove the claim — `docker compose down -v` followed by
> `scripts/setup.sh` on an empty machine — is destructive (it erases the live
> Buzz community, board, memories, prototypes and devenv leases) and has been
> deliberately skipped, so the audit is currently the *only* evidence. A green
> audit cannot catch: a producer that exists but is never invoked; one that is
> invoked, exits 0 and did nothing; one that writes the wrong *value*;
> `patches/` → `upstream/` drift (the audit reads `patches/`, the images build
> from `upstream/<proj>/opc/`, refreshed only by `scripts/prepare.sh`); or an
> ordering edge nobody wrote a row for. If you do have a machine you can
> destroy, running that rehearsal is what upgrades this from evidence to proof.

> **Known limit:** `scripts/setup.sh` warns but does not stop if
> `BUZZ_RELAY_URL` is still the `ws://localhost:3000` default — a clean
> machine will otherwise come up green on every check except one. Expert
> agents (e.g. the scientist profile) sign into Buzz from the `hermes`
> container, which cannot reach `ws://localhost:3000`, so
> `tests/scientist.sh`'s "is a relay member" check fails until you set
> a real `BUZZ_RELAY_URL` and recreate `buzz`/`frontdoor`/`hermes`. This is
> not a regression — the previous default (`ws://buzz:3000`) was silently
> non-canonical instead, which is worse — but it is a real manual step this
> guide is not able to script away, since only you know this machine's
> LAN/tailnet IP.

## First boot: verify the toolchain

`scripts/setup.sh` (and `docker compose up -d --build`) builds the shared
**nix seed** image (`opc/nix-seed:local`, from `patches/nix-seed/`) first —
every build service declares `depends_on: nix-seed` in docker-compose.yml and
its Dockerfile copies `/nix-seed` out of the seed image via
`COPY --from=nix-seed`, so no manual step is needed. To build the seed alone
(e.g. after editing `patches/nix-seed/Dockerfile`): `docker compose build nix-seed`
(or `docker compose build --with-dependencies`).

On the first boot with empty `*-mise` volumes (fresh install or after
`down -v`), each entrypoint auto-installs the mise-managed toolchains —
node@lts, bun@1.4.4, rust@stable, and the omp prebuilt — a few hundred MB of downloads
that can take a couple of minutes. Verify once the stack has settled:

```bash
docker exec opc-buzz-1 sh -c 'mise ls; just --version; gh --version; omp --version'
```

If a tool reports missing, it self-heals on the next boot (the nix seed
checks rg/mise/just/gh and re-adds the 8-tool set; the mise seed re-adds
node/bun/rust/omp when absent). Existing Bun installs and global version choices
are left untouched; the Bun bootstrap pin applies only when Bun is missing.

For an existing Paperclip container, install and select the same Bun version
without rebuilding:

```bash
docker compose exec -T -u root paperclip mise use -g bun@1.4.4
docker compose exec -T -u node paperclip bun --version
```

## Image prefix / project name

| `.env` var | default | purpose |
|---|---|---|
| `IMAGE_PREFIX` | `opc` | prefix of locally built images (`opc/buzz:local` …) |
| `COMPOSE_PROJECT_NAME` | `opc` | compose project name; prefixes named volumes. Change **before** first `up`; lets two stacks coexist on one host |

## Upgrading a component

**Recommended path: the `upgrade-opc-stack` skill** (`.claude/skills/upgrade-opc-stack/`).
It wraps `scripts/upgrade.sh` with a risk assessment, unconditional backup of
stateful volumes (`.claude/skills/upgrade-opc-stack/scripts/backup-volumes.sh`),
a user approval gate, post-upgrade verification, and an on-approval rollback
(`restore-volumes.sh`). Ask your agent to "upgrade <component> to <tag>" and it
runs the full flow.

The raw engine, for scripted/CI use:

- Verifies the tag exists on upstream (`git ls-remote --tags`), removes stale
  patched files from the submodule worktree, checks out the new tag, records
  the new submodule pointer, re-applies patches, then rebuilds + redeploys
  that component's services.
- ⚠ Patches were written against the pinned tag — a major upgrade may need
  patch edits. Review `git -C upstream/<proj> log --oneline <old>..<new>`
  before rebuilding if in doubt.
- Component → services mapping: `buzz` → buzz-keys/buzz/buzz-bootstrap/frontdoor/hermes-dashboard ·
  `hermes` → frontdoor/hermes/hermes-dashboard · `paperclip` → paperclip/paperclip-bootstrap/podenv ·
  `tencentdb` → tencentdb-core/bootstrap/hub/proxy. Dashboard and podenv are
  resumed because consistent backups stop their shared-volume writers too.
- To see available tags: `git -C upstream/<proj> ls-remote --tags origin`.

The stopped-volume snapshot includes Paperclip's prototype repositories,
prototyper home and shared keys, and TencentDB's persistent core config—not
only the main databases. `tests/upgrade-volume-restore.sh` exercises the real
helpers on disposable volumes: rollback restores original contents and removes
files created after the snapshot. Never restore over running writers.
Keep the matching old `patches/` and Compose build configuration with the
backup. Restore them before rebuilding old source through `scripts/upgrade.sh`,
which supplies the selected Paperclip tag and commit to all build products.

For Hermes `v0.22.2` → `v0.22.5`, upgrade both runtime surfaces through
the skill above (`scripts/upgrade.sh hermes v0.22.5` is its deployment engine).
Config advances from 50 to 51, removing the retired
`cron.bot_chat_delivery_timeout_seconds`; no `.env` change or manual state
migration is needed. Session schema 32 adds durable admission/execution receipts.
Back up `hermes-data`, `hermes-profiles`, and `frontdoor-hermes` together:
an old image alone is not a safe downgrade after new runtime history is written.
Restore all three volumes and their matching old deployment configuration.

ACP now submits to a persistent profile gateway instead of executing inside the
short-lived ACP process. The memory overlay carries `_meta.buzz.memoryEvents`
through durable admissions, metadata-sensitive retry identity, and per-admission
execution scope. Unannotated turns cannot inherit previous provenance; public
WebSocket callers cannot supply the native-only ingress field.

Hermes `v1.0.0` changes how the Buzz front door runs (config `_config_version`
57; the boot hook migrates the existing homes in place):

- **Resident chief gateway.** `frontdoor` now keeps one long-lived
  `hermes gateway run --external-supervisor` under `opc-gateway-supervisor.sh`
  (exit 75 restarts at once, 78 stops for good, anything else backs off; log:
  `$HERMES_HOME/logs/gateway-supervisor.log` in the frontdoor home). It is the
  only thing that starts that gateway; `hermes acp` is attach-only and waits for
  it, so a Buzz turn arriving during a cold boot waits instead of spawning a
  second one. There is no graceful drain on container stop. The gateway runs no
  Buzz platform adapter and no `api_server`.
- **Managed scope.** `/etc/hermes/config.yaml` (from
  `patches/{hermes,buzz}/managed-config.yaml`) now pins Kanban off,
  `platforms.buzz.enabled: false` and lazy installs off, so the dashboard or a
  hand edit cannot change them. Old seed lines left in an existing `config.yaml`
  are harmless; managed scope overrides them.
- **Dashboard is an observer.** It has no Chat tab, the embedded-chat
  WebSocket endpoints (shell/PTY, `/api/ws`, events) are off, and it never starts or replaces a gateway
  (`OPC_HERMES_DASHBOARD_OBSERVER=1`, `OPC_HERMES_GATEWAY_ATTACH_ONLY=1`). The HTTP Files page is not
  gated, so a signed-in operator can still read the chief's key files there
  (`.agent.nsec`, `.paperclip-api.key`, `.opc-control.key`,
  `.opc/git/.nostr-key`). Use
  the Webapp below to talk to the chief outside Buzz. The cross-container
  `hermes-native-shared-home` / `hermes-native-tui` overlays are gone.
- **Sign-in variable.** Only `HERMES_DASHBOARD_PASSWORD` is supported; the
  frontdoor entrypoint hashes it and unsets the plaintext. Do not set upstream's
  `HERMES_DASHBOARD_BASIC_AUTH_PASSWORD`/`_SECRET` yourself.
- **Cron now fires.** The resident gateway runs Hermes's cron ticker, so any
  job the chief created with its cronjob tool will really trigger. List them
  before upgrading an existing machine and remove the ones you do not want.
- **Back up first.** Config 57 is a one-way migration: back up `hermes-data`,
  `hermes-profiles` and `frontdoor-hermes` together (the upgrade skill does it).

Verify with `tests/migrations.sh hermes`, `tests/connectivity.sh`,
`tests/scientist.sh`, `tests/memory-scope.sh` and `tests/webapp.sh` (the last two
are disruptive: `memory-scope.sh` stops and restarts `tencentdb-core`; `webapp.sh` kills
the frontdoor gateway, restarts and recreates `frontdoor`, and briefly edits its
`config.yaml`).
Both images retain the selected release/commit stamps and the gateway image's
upstream `/opt/hermes/uv-cache` seed.

Existing scoped provider credentials remain authoritative. An expired key in a
profile's `.env` can therefore survive a Compose key rotation. Only if the default
gateway and Scientist are intended to share the stack key, explicitly refresh
their scoped bindings below; otherwise rotate their own keys in the dashboard.
This does not change the entrypoint's preserve-existing-credentials policy.

```bash
docker compose exec -T -u 10000 hermes /opt/hermes/.venv/bin/python - <<'PY'
import os
values = {name: os.environ[name] for name in ("OPENAI_API_KEY", "OPENCODE_API_KEY")}
assert all(values.values()), "Configure the stack provider key first"
from hermes_constants import set_hermes_home_override, reset_hermes_home_override
from hermes_cli.config import save_env_value_secure
bindings = {
    "/opt/data": ("OPENAI_API_KEY", "OPENCODE_API_KEY"),
    "/opt/data/profiles/agt-scientist": ("OPENAI_API_KEY",),
}
for home, names in bindings.items():
    token = set_hermes_home_override(home)
    try:
        for name in names:
            assert save_env_value_secure(name, values[name])["success"]
    finally:
        reset_hermes_home_override(token)
print("Selected scoped provider credentials refreshed; no secrets printed")
PY
docker compose restart hermes
```

For the October stable cutover (`desktop-v0.5.28`, `v0.21.7`,
`v2026.1012.0`, `v2.0.2`):

- Build corrected images before downtime. Hermes now needs PM-managed Python
  3.14, prepared frontend products and config version 50 on both surfaces.
  Buzz/Hermes overlays are coupled: after backing up all old state, align both
  submodule pins before running `prepare.sh`; do not prepare the new config
  seeds against the old Hermes pin.
- Hermes multiplex now scopes the default profile as well as experts. The
  gateway entrypoint maintains its private `.env`: the listener key follows
  Compose rotation/revocation; missing provider credentials are seeded once
  and existing dashboard edits are preserved. The dashboard never writes
  these gateway credentials into the separate frontdoor home. When rotating
  a provider key, update any existing profile-specific key in the dashboard.
- Drain every old Paperclip server/worker before its SQLite restore-lock
  protocol takes over. Only after writers stop may leftover legacy
  `locks/directory-merge/<hash>.lock/` directories be moved aside. Never move
  or delete the new `.lock.sqlite` files while writers can run.
- The Paperclip tag omits two declared server dependencies from its lock
  importer. The local zero-fuzz lock overlay restores the resolved graph;
  frozen installation remains mandatory.
- Paperclip's ACPX host environment is now closed. The local omp adapter
  explicitly retains its shared mise/Nix/Git roots, development lease settings,
  public preview address and provider credentials; remote targets inherit no
  ambient host capability. Existing explicit adapter values still win.
- Connection-intent MCP access is task-bound. Unscoped manual runs do not
  advertise that unavailable capability; assigned-task runs keep the same
  authenticated connection/project MCP paths and authorization guards.
- Both shipped ACPX versions (local 0.12.0 and provider-pack 0.13.1) need the
  scoped-terminal overlay. Terminals must inherit the prepared run environment,
  not the server environment, and apply explicit request overrides afterward.
  Keep the matching package-patch hashes in the frozen lock and preserve both
  corrected patch files through the provider-pack build. Run
  `tests/paperclip-acp-terminal.sh`: it uses real terminal callbacks and API
  authentication without model calls, checks both versions, then deletes only
  its marked zero-cost fixtures. This is not remote deployment verification.
- omp 18.1.15 native Python Eval deliberately filters its kernel environment.
  Running CLI subprocesses there does not inherit `PAPERCLIP_*`, `DEVENV_*`,
  Nix/Git configuration or Podman connection settings. Use the native `bash`
  tool / ACP terminal for lease and authenticated runtime commands. Do not
  widen Eval's secret boundary to make that different execution path pass.
- TencentDB preflight checks all four overlays independently. Keep the
  current SQLite/local backend and env-directed model routing. The new
  model-group table is recreated on metadata-store initialization; do not
  depend on that feature's restart persistence without correcting upstream.
- Health is insufficient: run migration gates, real ACP/inference, persisted
  memory write/recall, and prototype preview restoration after cutover.

When upgrading Buzz across `desktop-v0.5.25`, migration 0049 adds a
`thread_metadata` index. On an existing, populated database, build it
concurrently **before** running `scripts/upgrade.sh buzz ...` so the migration
does not block writes while building it. This is safe to rerun when the
index already exists; verify the final query reports `t` for all three flags
and the same columns/order as the create command. An existing index with a
different definition must be corrected before proceeding.

```bash
index=$(docker compose exec -T buzz-db psql -U buzz -d buzz -v ON_ERROR_STOP=1 \
  -Atqc "SELECT to_regclass('public.idx_thread_metadata_window');")
if [ $? -eq 0 ] && [ -z "$index" ]; then
  docker compose exec -T buzz-db psql -U buzz -d buzz -v ON_ERROR_STOP=1 \
    -c 'CREATE INDEX CONCURRENTLY idx_thread_metadata_window ON public.thread_metadata (community_id, root_event_id, event_created_at DESC, event_id ASC);'
fi
docker compose exec -T buzz-db psql -U buzz -d buzz -v ON_ERROR_STOP=1 \
  -c "SELECT indisvalid, indisready, indislive, pg_get_indexdef(indexrelid) FROM pg_index WHERE indexrelid = 'public.idx_thread_metadata_window'::regclass;"
```

## LLM provider: any OpenAI-compatible endpoint

`OPENAI_API_KEY`, `OPENAI_BASE_URL` and `OPENAI_MODEL` in `.env` are the single
source of truth for the whole stack — front door, hermes gateway (and every
Paperclip agent on the `hermes_gateway` adapter), omp agents, and TencentDB
memory. `OPENAI_MODEL` is the model id **as the endpoint names it**; there is
no provider name to configure and no model list to extend. Switching:

```bash
# .env
OPENAI_BASE_URL=https://api.commandcode.ai/provider/v1
OPENAI_MODEL=deepseek/deepseek-v4.1-flash
docker compose up -d          # entrypoints reconcile, no rebuild
```

Shipped defaults are OpenCode Go (`https://opencode.ai/zen/go/v1`) with
`deepseek-v4.1-flash`. `BUZZ_AGENT_MODEL` (front door) is empty by default and
follows `OPENAI_MODEL`; set it only to run the front door on a different model.

| Project | Where the model/key is configured | UI-editable? |
|---|---|---|
| Hermes gateway | `config.yaml` (`provider: custom`, `base_url`, `default`), seeded and reconciled from `OPENAI_*` | **Yes — dashboard http://localhost:9119**, or `/model` in a chat |
| Frontdoor relay (Buzz ACP) | `config.yaml` in the frontdoor home, same reconcile, model = `BUZZ_AGENT_MODEL` or `OPENAI_MODEL` | **Yes — shared Hermes dashboard config/model pages** |
| omp (front door terminal + Paperclip agents) | `models.yml`/`config.yml` in the omp agent dir: provider `opc` = `OPENAI_BASE_URL`, `apiKey` read from `OPENAI_API_KEY`, `modelRoles.default: opc/$OPENAI_MODEL` | `omp config set` / edit `models.yml` |
| Paperclip (hermes_gateway agents) | inherits the hermes gateway model | Agent adapter fields in the Paperclip UI |
| TencentDB memory | `TDAI_LLM_*` / `LLM_*` / proxy upstream, defaulting to `OPENAI_MODEL` / `OPENAI_BASE_URL` | Panel has ApiKeys + knowledge LLM-binding pages |
| Buzz relay | None needed | — |

### Model metadata: context window / max tokens

Nothing is hardcoded and nothing is scraped at boot. The seeded omp provider
entry carries only `baseUrl`, `apiKey`, `api`, `id` and `name`; **context
window, output cap, thinking levels, image support and pricing are resolved by
omp from its bundled catalog row for the same model id** (merge order step 4 in
omp's `docs/models.md`: a custom `models` entry that omits metadata inherits the
bundled reference matched by id). Measured on the Command Code endpoint:

```bash
docker compose exec -T -u root -e HOME=/opt/data frontdoor \
  sh -lc 'cd /tmp && omp models --json' \
  | python3 -c 'import json,sys; [print(r["selector"], r["contextWindow"], r["maxTokens"]) for r in json.load(sys.stdin)["models"] if r["provider"] == "opc"]'
# -> opc/deepseek/deepseek-v4.1-flash 1048576 943718
```

`GET $OPENAI_BASE_URL/models` does report `context_length` (1,000,000 for that
model), but it is deliberately not consumed: that would make container boot
depend on the endpoint being reachable and parseable, and the catalog row is
richer (output cap, effort tiers, price) than that field.

Set `OMP_MODEL_CONTEXT_WINDOW` / `OMP_MODEL_MAX_TOKENS` in `.env` when the
endpoint's limits differ from omp's bundled match, or when no catalog row
matches. These values override omp's local budget, not the provider's limits.
For Magpie's `codex/gpt-6.2-sol:high`, use `500000` / `128000` if its
`/v1/models` lists those limits for `codex/gpt-6.2-sol`. The `:high` suffix
selects the reasoning effort at Magpie.

Reconciliation rule (`patches/*/opc-model-seed.sh`, one file, three copies
checked byte-identical by `scripts/prepare.sh`): the entrypoint records the
exact value it last wrote and moves a field only while it still holds that
value. A model chosen in the dashboard or with `/model` therefore survives
restarts, and `models.yml` edited by hand is left alone (with a warning).
Existing `models.yaml` / `models.json` and `config.yaml` are never shadowed
by generated `.yml` files. Model ids are serialized as strings,
including ids beginning with `@`. Shared omp provider/role writes and each
model/ledger transaction are locked; the dashboard does not reconcile the
frontdoor home's model, so `BUZZ_AGENT_MODEL` has one owner.

Gateway default and expert profile `.env` provider values use a separate
`.opc-provider-seed.json` ledger of **hashes**, not a second plaintext key
copy. OPC rotates/revokes values it seeded, preserves operator changes and
deliberate blanks, and adopts a matching nonempty pre-ledger value. The
provider key and endpoint are checked as a pair before either is published.
If one is operator-owned and differs from Compose, both scoped values and
that profile's `config.yaml` model/endpoint stay unchanged: credentials must
not be sent to the wrong provider.

### Existing installation: install this reconcile once

Code changes need a rebuild once; later endpoint/model changes only need
`docker compose up -d`:

```bash
scripts/prepare.sh
docker compose up -d --build buzz frontdoor hermes hermes-dashboard paperclip
```

If the profile already matches Compose, this boot records its provenance
automatically. A differing **pre-ledger** secret has no trustworthy ownership
history, so OPC warns and preserves it instead of guessing. Only if you want
the default and Scientist profiles to use the current Compose provider,
explicitly align their three provider variables below. This replaces those
profile overrides, preserves unrelated secrets and listener keys, and never
prints provider keys. Skip it for intentional per-profile providers.

```bash
docker compose exec -T hermes /opt/hermes/.venv/bin/python - <<'PY'
import importlib.util
import os
from pathlib import Path
import re

spec = importlib.util.spec_from_file_location("seed", "/usr/local/lib/opc-default-env.py")
seed = importlib.util.module_from_spec(spec)
spec.loader.exec_module(seed)
root = Path(os.environ.get("HERMES_HOME", "/opt/data"))
uid, gid = int(os.environ.get("HERMES_UID", "10000")), int(os.environ.get("HERMES_GID", "10000"))
for home in (root, root / "profiles/agt-scientist"):
    if not home.is_dir():
        continue
    path = home / ".env"
    text = path.read_text() if path.exists() else ""
    text = re.sub(r"(?m)^[ \t]*(?:export[ \t]+)?(?:OPENAI_API_KEY|OPENAI_BASE_URL|OPENCODE_API_KEY)[ \t]*=.*(?:\n|$)", "", text)
    seed.write_private(path, text)
    seed.sync_default_env(path, provider_only=home != root)
    for file in (path, home / ".opc-provider-seed.json"):
        if file.exists():
            os.chown(file, uid, gid)
PY
docker compose restart hermes
```

Regression gates: `tests/model-seed.sh` (offline) and
`python3 tests/hermes-model-startup.py` (copies the current patches into a
disposable built Hermes image, with no network or persistent volumes; does
not restart the running stack).

| Project | Repo |
|---|---|
| Buzz | block/buzz |
| Hermes | NousResearch/hermes-agent |
| Paperclip | paperclipai/paperclip |
| TencentDB-Agent-Memory | TencentCloud/TencentDB-Agent-Memory |

The pinned tags are deliberately **not** written here. This table used to carry
them and every entry but one had gone stale — it still claimed hermes
`v2026.8.16` and a paperclip `canary/` tag long after both had moved. A pin is
a machine-readable fact and restating it in prose only creates a second, wrong
copy. Ask the machine:

```bash
scripts/outdated.sh    # current pin, newest stable tag, how far behind
```

## Setup pages (after `docker compose up -d`)

| Project | URL | What you do there |
|---|---|---|
| **Paperclip** | http://localhost:3100 | Auto-bootstrapped by the `paperclip-bootstrap` one-shot: first admin (log in with `PAPERCLIP_ADMIN_EMAIL` / `PAPERCLIP_ADMIN_PASSWORD` from `.env`), default company, the Fullstack Engineer executor agent, and the frontdoor API key (written to the keys volume — no manual step). Then, optionally, Agents → add a **Hermes Gateway** agent: `apiBaseUrl: http://hermes:8642`, `apiKey: <HERMES_API_SERVER_KEY from .env>`. |
| **Hermes dashboard** | http://localhost:9119 | Basic auth: `HERMES_DASHBOARD_USERNAME` / `HERMES_DASHBOARD_PASSWORD` from `.env`. Served by the `hermes-dashboard` container over the Buzz front door's hermes home — **Sessions** (Automation/All filter 才看得到 ACP session) 與 **Logs → AGENT** (live agent log, 含 `acp::thought` chain-of-thought, 由 frontdoor 的 RUST_LOG + tee 餵進 `/opt/data/logs/agent.log`)。Kanban disabled by managed scope。v1.0.0 起它是**觀察者**: 無 Chat 分頁, 且 attach-only (只 discover frontdoor 的常駐 gateway, 不啟動也不取代它)。與 frontdoor 同帳密, 頁面編輯不會動到 managed scope 的 key。 |
| **Hermes API server** | http://localhost:8642 | OpenAI-compatible gateway (`API_SERVER_KEY`). Swagger under `/docs` if exposed. |
| **Buzz** | http://localhost:3000 | Git repos browser (`BUZZ_SERVE_GIT_WEB_GUI`). Buzz's real surface is the **desktop app**: download Buzz Desktop, add workspace `ws://<this-machine-LAN-IP>:3000`, then ask the owner for an invite code (relay is closed by default — see below). |
| **TencentDB panel** | http://localhost:8125 | Log in with the admin key `TENCENTDB_ADMIN_USER_KEY` from `.env` (created automatically by the one-shot init-admin container). Create Teams/Agents/Tasks, browse memory (L0–L3). |
| **TencentDB knowledge** | http://localhost:8424/docs | Knowledge service Swagger (wiki / code-graph). |
| **TencentDB proxy** | http://localhost:8096 | LLM forward proxy with memory injection. Point a coding agent at it (see below). |

The three execution lanes stay separate: **Fullstack Engineer** owns durable,
end-to-end production implementation; **Prototyper** produces the smallest
inspectable named preview artifact; **Scientist** runs disposable experiments
that produce evidence and backlog recommendations, not production code.

### Phone backup channel: the chief's Webapp

The frontdoor's resident gateway serves Hermes's Webapp (container port 9120),
so you can talk to the chief of staff from a phone when Buzz is unreachable. It
is published on host loopback only (`127.0.0.1:${HERMES_WEBAPP_PORT:-9120}`;
default 9120). To reach it over the tailnet over HTTPS, put `tailscale serve`
in front of it, the same way the Buzz relay is already served:

```sh
# host，一次性；Buzz relay 已用同一套 tailscale serve
tailscale serve --bg --https=8443 http://127.0.0.1:9120
# .env
HERMES_WEBAPP_PUBLIC_URL=https://<machine>.<tailnet>.ts.net:8443
docker compose up -d frontdoor
```

Then open that URL on the phone and sign in with `HERMES_DASHBOARD_USERNAME` /
`HERMES_DASHBOARD_PASSWORD` (the same pair as the dashboard). Notes:

- Without `tailscale serve` (and `HERMES_WEBAPP_PUBLIC_URL` empty) the Webapp is
  host-local only: with credentials set it still signs in, but only on the
  loopback-published port.
- Blank credentials do not break Buzz: the Webapp just stays off and the gateway
  falls back to its private listener. (Compose still needs the credentials set:
  `hermes-dashboard` declares them with `:?`, so `docker compose up` fails on a
  blank `.env` even though the frontdoor itself has no such check.)
- A gateway restart signs the phone out (no signing secret is configured on
  purpose); sign in again.
- The login keeps tailnet strangers out; it does not protect against the chief
  itself (threat model in `docs/agents/hermes-runtime.md`).
- Turns typed here are written to memory as `webapp:owner` (see the memory bullet
  below), unlike cron or other internal turns.

### Buzz: adding users (closed relay, default)

1. The relay identity is auto-generated into the `opc-keys` volume on first boot.
2. The relay owner's pubkey is already a member. For your desktop app and any
   other device: find the device's Nostr pubkey, then add it as a member:
   ```bash
   docker compose exec buzz sh -c \
     'DATABASE_URL="$DATABASE_URL" REDIS_URL="$REDIS_URL" \
      BUZZ_RELAY_PRIVATE_KEY=$(cat /keys/relay.nsec) RELAY_OWNER_PUBKEY=$(cat /keys/relay.pub) \
      BUZZ_RELAY_URL=http://localhost:3000 \
      buzz-admin add-member --pubkey <device-pubkey-hex> --role member'
   ```
3. In the Buzz desktop app, add workspace `ws://<this-machine-LAN-IP>:3000`.
   The relay also serves an invite landing page (`POST /api/invites` mints
   NIP-98 invite codes that `/invite/<code>` claims) if you prefer that flow.
4. **Bind the front-door agent to you.** This step cannot run before step 3 —
   it resolves a live human account out of `buzz-db`, and one only exists once
   you have signed in from the desktop app:
   ```bash
   scripts/set-buzz-agent-owner.sh <your-display-name-or-64-hex-pubkey>
   ```
   It writes only public config to `.env` (`BUZZ_ACP_AGENT_OWNER`,
   `BUZZ_AUTH_TAG`; your pkey stays on the host, named by
   `BUZZ_OWNER_KEY_FILE`, and is never passed into a container), recreates
   `frontdoor`, and verifies four ownership surfaces. **Two things stay broken
   until you run it**, both silently: the desktop's ACP activity panel shows
   "No ACP activity yet" (those frames are encrypted to the owner), and passive
   memory capture drops every turn (see "Frontdoor memory hardening" below).
   It refuses to rotate an owner that is already set — run it from the account
   that owns the agent.

The front-door Hermes (buzz-acp → `hermes acp`) is added as a relay member
automatically by the `buzz-bootstrap` one-shot container on first boot, and
runs in the relay's network namespace, so it always reaches the relay
regardless of what `BUZZ_RELAY_URL` resolves to — but it still uses the SAME
canonical `BUZZ_RELAY_URL` you set in `.env` (the value the relay's community
binding is derived from), not a hardcoded `ws://localhost:3000`. Chat with it
in any Buzz channel via @mention.

To open the relay instead (LAN-only self-hosting), set
`BUZZ_REQUIRE_RELAY_MEMBERSHIP=false` in `.env` before first `up` (any
pubkey can then connect; no invites needed).

## Agent wiring

- **Paperclip → Hermes**: in Paperclip create an agent with adapter
  `Hermes Gateway`: `apiBaseUrl: http://hermes:8642`, `apiKey: <HERMES_API_SERVER_KEY>`.
- **TencentDB Knowledge Plane (Hermes, PRD v10.1)**: the `memory_tencentdb`
  MemoryProvider is seeded into both Hermes containers (Buzz front door +
  gateway) and connects to the containerized MemoryCore gateway
  (`tencentdb-core:8420`; gateway key = `TENCENTDB_GATEWAY_API_KEY`). Memory
  scope: team `opc`; agent id = `agt-hermes-front-door` (front door; the
  `agt` prefix is required by the Memory Hub panel's asset-id parsing) or the
  active Hermes profile (gateway workers — per-profile memory via
  `agent_identity`). The `tencentdb-bootstrap` one-shot provisions the
  Team/Agent loadouts in the kernel meta registry automatically — the panel
  (http://localhost:8125) renders them without manual setup. Confirm
  `memory-tencentdb Gateway already running` in hermes/frontdoor logs.
- **Frontdoor memory hardening**: passive capture is gated on protocol structure (the per-block ACP `_meta` that buzz-acp attaches — `_meta.buzz.memoryEvents`) and writer identity (`MEMORY_TRUSTED_WRITERS`, entries `<channel>:<principal>` with a bare 64-hex meaning `buzz:<hex>`; it defaults to `<BUZZ_ACP_AGENT_OWNER>,webapp:owner` — no extra `.env` key needed. The Webapp turn is stamped by the gateway as `_meta.opc.memoryEvents`, channel `webapp`, principal `owner`). **Passive capture therefore does not work until you have bound an agent owner** (step 4 of "Buzz: adding users" above): that script resolves a live human account out of `buzz-db`, so on a machine nobody has signed into with Buzz Desktop yet the allowlist has no `buzz:` entry (only `webapp:owner`) and every Buzz turn drops as `untrusted-writer`. It is fail-closed on purpose, and the frontdoor log carries a `capture_mode=projected but MEMORY_TRUSTED_WRITERS has no Buzz owner` WARNING while it lasts. Prompt **text** is never evidence — a message may render a well-formed `<buzz-event>` header and still not be captured, because nothing parses it. Anything dropped is recorded in a metadata-only ingress log, and L2/L3 recall arrives as a per-session snapshot. The pre-hardening pool is deliberately **not** migrated — with a single operator it holds only the operator's own words — but know the two consequences: recall has no session dimension, so old rows keep entering every new thread, and the L3 persona re-seeds itself from the previous one. If a second human ever writes through Buzz, re-evaluate. Deploy it with:
  ```bash
  scripts/prepare.sh
  docker compose build frontdoor hermes
  docker compose up -d frontdoor hermes hermes-dashboard
  sh tests/memory-scope.sh
  ```
- **TencentDB memory for other coding agents** (Codex/Claude/… — PRD phase K3,
  optional): point an agent's LLM base URL at the proxy
  `http://localhost:8096/<agent>/<spaceId>` with headers
  `x-team-id` / `x-agent-id` / `x-task-id` (create Team/Agent/Task in the
  panel first). See `upstream/tencentdb-agent-memory/INSTALL.md`.

## GitHub integration (dev flow → paperclip ticket → omp → gh → buzz link)

In Buzz (or the chief's Webapp) tell the agent 「開發 xx」: the agent
clarifies, creates a Paperclip ticket, Paperclip's runtime invokes omp to
develop, omp runs `gh repo create --private --push` and posts the repo link
into the ticket, and a watcher in the frontdoor container posts the link to
your Buzz channel automatically. Paperclip never touches Buzz — all Buzz
traffic is the frontdoor agent's own identity.

The Paperclip image includes `git-lfs` and enables its Git filters at the
system level, so LFS files are materialized during checkout without a per-agent
install. A `git-lfs was not found on your path` error during `git worktree add`
means the server failed before the agent could run. For an existing deployment,
run `scripts/prepare.sh && docker compose up -d --build --no-deps paperclip`
during a maintenance window; this recreates Paperclip and interrupts any runs
or unmanaged previews in that container.

Setup (one-time):

1. **Host prereqs**: `~/.ssh` (config + keys), `~/.config/gh` (logged in,
   `gh auth status`), `~/.gitconfig` (`[user] name/email`).
2. **Sync credentials**: automatic — the `host-sync` compose one-shot
   mirrors `~/.ssh`, `~/.config/gh`, and `~/.gitconfig` into the
   `opc-gh-creds` named volume (mounted at `/creds` in
   paperclip/hermes/frontdoor) on every `docker compose up`, so
   `down -v` + `up -d` needs no manual step. Only after host credential
   *changes* (new key, `gh auth login`, gitconfig edit) re-run manually:
   ```bash
   scripts/sync-gh-creds.sh
   ```
   Rewrites ssh `IdentityFile` paths to the container layout and pre-seeds
   the `github.com` host key. No rebuild needed.
   The generated `/creds/git/config` includes a credential helper scoped to
   `https://github.com`: plain agent `git fetch` / `git push` use
   `gh auth git-credential`, which reads `GH_TOKEN` / `GITHUB_TOKEN` or the
   synced gh login. Tokens are never written into this Git config; host
   credential helpers are not copied. SSH URLs still use the existing SSH setup.
   Existing installs pick up this helper by running `scripts/sync-gh-creds.sh`
   above; no image rebuild or Paperclip restart is needed.
   Offline regression: `python3 tests/github-git-auth.py -v` (requires Docker,
   Git and gh; uses fixture credentials and no network).
3. **Managed private-repository checkouts**: set `GITHUB_TOKEN` in `.env`
   (a PAT or the output of `gh auth token --hostname github.com`; do not
   paste it into tickets). Compose passes it to the Paperclip server.
   Managed GitHub identities and company token secrets take precedence.
   With a token, Paperclip uses HTTPS auth for both HTTPS and GitHub SSH URLs.
   This is separate from the ambient `/creds` SSH/gh configuration; it does
   not automatically extract or refresh the host's gh token.
   After setting or rotating the token, recreate only Paperclip (no image rebuild):
   ```bash
   docker compose up -d --no-deps --force-recreate paperclip
   ```
   `docker compose restart` alone does not load changed `.env` values.

### Frontdoor: private-repo reading during a conversation

Reading source code to discuss architecture or direction belongs to frontdoor;
it does not require a Paperclip ticket. Implementation and independently
assigned deliverables still follow the existing routing rules. No prompt or
expert-profile permissions are changed by this credential fix.

Frontdoor reuses the **same personal GitHub login and its existing permissions**,
including write access if the host login has it. This is not a read-only token
or a security boundary enforced by the prompt. Its root entrypoint copies only
`/creds/gh/{hosts.yml,config.yml}` into `$HERMES_HOME/.config/gh`, and generates
`$HERMES_HOME/.config/git/config`, owned by the runtime uid (normally 10000).
Credential directories are mode 700 and files mode 600. The shared `/creds`
volume is read-only in frontdoor; its host uid ownership is left untouched.
Hermes gateway experts and Paperclip keep their existing credential setup.

GitHub HTTPS Git uses `gh auth git-credential`. GitHub SSH-style URLs
(`git@github.com:owner/repo.git` and `ssh://git@github.com/owner/repo.git`)
are rewritten to HTTPS, so neither copying SSH private keys nor installing
SSH in frontdoor is necessary. The ACP launcher sets these paths before
dropping privileges; credentials remain in files rather than token environment
variables that Hermes may scrub from terminal children.

Apply to an existing stack (no volume deletion or state migration):

```bash
scripts/prepare.sh
docker compose build frontdoor
docker compose up -d --no-deps --force-recreate frontdoor
```

After host login rotation or logout, refresh the shared source and restart
frontdoor to reconcile its copy. Missing source login files remove their
previous mirrors, so a removed login is not retained across boots:

```bash
scripts/sync-gh-creds.sh
docker compose restart frontdoor
```

Verify as the actual runtime uid, not root. Replace `owner/private-repo`:

```bash
docker compose exec -T -u 10000 frontdoor sh -c '. /usr/local/bin/opc-gh-seed.sh; opc_gh_env; gh api repos/owner/private-repo --jq .full_name; git ls-remote git@github.com:owner/private-repo.git HEAD'
python3 tests/frontdoor-git-auth.py -v
```

The offline regression uses the frontdoor image and shared Nix store, fixture
credentials, and no network or real credential/home volumes. It covers the
1000→10000 uid boundary, credential rotation/removal, GitHub URL conversion,
and withholding credentials from unrelated hosts.

The Paperclip admin/company/API key are created automatically by the
`paperclip-bootstrap` one-shot (see Setup pages above); the executor agent is
created or reconciled. An existing agent named exactly `OMP Engineer` is
renamed in place to `Fullstack Engineer` by ID, while genuine custom names stay
custom. To apply this reconciliation to an existing install:

```bash
scripts/prepare.sh
docker compose build paperclip && docker compose up --force-recreate --no-deps paperclip-bootstrap
```

The frontdoor and hermes entrypoints load `PAPERCLIP_API_KEY` from the keys
volume at boot.

How it works: entrypoints set `GIT_SSH_COMMAND` / `GH_CONFIG_DIR` /
`GIT_CONFIG_GLOBAL` from `/creds` (paperclip's omp inherits them), the
`paperclip-api` skill teaches the agents the REST surface
(bearer `PAPERCLIP_API_KEY`). The event bridge posts terminal issue
notifications back to the original Buzz thread.

### Buzz-origin ticket creation: avoid metadata-only duplicate wakes

For Buzz requests, pass both `--buzz-channel <channel-uuid>` and
`--buzz-event <event-id-hex>` during `opc-paperclip engineering-ticket create`
or `prototype-ticket create`; on other surfaces omit both. The helper creates
an **unassigned backlog** draft, writes one combined `BUZZ_CHANNEL` /
`BUZZ_EVENT` comment, reads comments back to verify the exact origin, then
assigns and activates once (`todo` by default; explicit engineering backlog
stays backlog). Marker write/readback failure leaves the draft unassigned
in backlog and exits nonzero; do not activate it manually.

Backlog alone does not prevent comment wakes on assigned tickets. Posting
routing metadata after assignment can queue a second run and reopen `done`.
Never add routing marker comments separately to assigned/running/completed
tickets; legitimate work-comment wakes remain enabled. An already-active
prototype returned by the helper keeps its original thread without a new
marker, reassignment, or reopening. Research/expert raw API requests follow
the same Buzz-only unassigned-draft → combined marker → readback → assignment
sequence and reject deduplicated draft responses before commenting, as documented
in the skill; there is no research helper.

The Paperclip `unassigned-comment-wake.patch` overlay also fences its background
comment-wake decision: a comment accepted without an assignee cannot acquire a
later assignee during asynchronous readback. Call ordering alone cannot guarantee
this. Ordinary comments accepted on already-assigned issues still wake normally.

To deploy the helper, matching skills, and Paperclip wake fence:

```bash
bash tests/paperclip-workspace-routing.sh --fixture
scripts/prepare.sh
docker compose build frontdoor
docker compose build hermes paperclip
docker compose up -d --no-deps --force-recreate --wait paperclip frontdoor hermes hermes-dashboard
```

The offline fixture gate exercises ticket creation and the origin-before-
activation ordering without a live stack. Recreating the runtimes and dashboard
loads the new helper and boot-syncs the image-owned skill into existing profiles.
The Paperclip image build applies the overlay with `--fuzz=0` and runs the focused
comment-wake regression tests. No event-bridge rebuild or routing-schema change
is required.

### QA feedback in Buzz: continue the ticket when acceptance failed

Reply to the preview or its Paperclip notification; no issue number is needed
when the reply identifies one ticket. The frontdoor checks the configured Buzz
operator's identity and resolves the related Paperclip issue. If the feedback
fails that issue's original acceptance criteria, it adds the feedback and
returns the same ticket to its assignee. A `done` ticket without recorded
approval can be resumed. A new requirement uses a separate linked ticket.

Reply directly to the notification or name the issue in the thread if there are
multiple matches. An unverified sender cannot dispatch rework. If a formal
review is pending, use the board's review workflow rather than opening a
duplicate.

### Ticket previews: test a code ticket in the browser

A code ticket can carry a preview, like a review app: a Paperclip runtime
service on the ticket's own git worktree, served at
`http://<PAPERCLIP_PUBLIC_URL host>:21012`–`21015`. No extra ticket is needed
to open, rebuild or close it, and opening/closing costs no agent run.

In the ticket's Buzz thread:

| You say | What happens |
|---|---|
| “做完順便開環境讓我測” when asking for the work | The ticket gets the `preview` label. The engineer commits an executable `.paperclip/preview` (builds the commit, serves in the foreground on `$HOST:$PORT`) and hands off as `in_review` assigned to you. The front door then opens the preview and posts the URL with its own check. |
| 開環境 / 重開環境 | Opens, or rebuilds and restarts, the preview of that ticket. While the ticket is still in progress, it serves work in progress. |
| 關掉環境 | Stops the preview; the ticket status is unchanged. |
| 測試通過 | The ticket becomes `done` (accepted, not merged); event-bridge stops the preview within a few seconds. |
| A problem report | The ticket goes back to the engineer that delivered it; event-bridge stops the preview until the next hand-off. |
| 開環境 on a `done` ticket | The ticket gets the `preview` label (asking later counts the same as asking up front), and the front door reopens it through the engineer (`buzz-feedback continue --preview`, one run): the engineer restores the ticket's branch from the remote and hands off as `in_review` instead of finishing as `done`, then the preview opens. Reopening without that run could serve the base branch instead of the change. Work already accepted or merged is not reopened: previewing main is a new ticket. |

Four previews can run at once. When all four are taken, the front door names
the tickets that hold them and asks which to close; it never evicts one.
Operator view and manual stop:

```bash
docker compose exec -T -u 10000 frontdoor opc-paperclip preview status
docker compose exec -T -u 10000 frontdoor opc-paperclip preview down --issue OPC-N
tests/engineering-preview.sh   # live end-to-end gate; needs no LLM
```

**Existing machines, once.** The preview port slice (devenv's HTTP pool shrinks
to 21000-21011, previews take 21012-21015) is fixed when the paperclip container
is created, and the helper, bridge and skills live in the images. First check
that no devenv HTTP lease already sits on a port the slice takes over:

```bash
docker compose exec paperclip devenv list   # any http lease on 21012-21015?
```

If one does, move it before redeploying, or that lease and a ticket preview
will both claim the same port. devenv has no move: `docker compose exec paperclip
devenv release <key>` drops the **whole** lease — its database, valkey and S3
data included, not only the port — so dump anything worth keeping first, then
provision it again after the redeploy (it gets a port from the smaller
21000-21011 pool, so whatever used the old port must pick up the new `.env`).
Then:

```bash
scripts/prepare.sh
docker compose build paperclip frontdoor hermes event-bridge
docker compose up -d paperclip frontdoor hermes hermes-dashboard event-bridge
```

Do not add `--no-deps buzz` here; buzz and frontdoor share a network namespace.

### Paperclip workspace and concurrency operator commands

The `opc-paperclip` helper is installed in Buzz and Hermes. Run these
inspection and mutation commands inside the `hermes` container as the runtime
user. `docker compose exec` does not inherit Hermes PID1's board-key export, so
each command reads the runtime-readable seeded expert-profile mirror into
`PAPERCLIP_API_KEY` inside a nested shell without printing the key. Do not
replace these with hand-written curl payloads:

```bash
docker compose exec -T -u 10000 hermes sh -c 'export PAPERCLIP_API_KEY="$(cat /opt/data/profiles/agt-scientist/.paperclip-api.key)" && exec opc-paperclip agent concurrency show --role engineer'
docker compose exec -T -u 10000 hermes sh -c 'export PAPERCLIP_API_KEY="$(cat /opt/data/profiles/agt-scientist/.paperclip-api.key)" && exec opc-paperclip agent concurrency set --role engineer --max 6'
docker compose exec -T -u 10000 hermes sh -c 'export PAPERCLIP_API_KEY="$(cat /opt/data/profiles/agt-scientist/.paperclip-api.key)" && exec opc-paperclip agent concurrency reset --role engineer'
docker compose exec -T -u 10000 hermes sh -c 'export PAPERCLIP_API_KEY="$(cat /opt/data/profiles/agt-scientist/.paperclip-api.key)" && exec opc-paperclip project workspace show --repo owner/repo'
docker compose exec -T -u 10000 hermes sh -c 'export PAPERCLIP_API_KEY="$(cat /opt/data/profiles/agt-scientist/.paperclip-api.key)" && exec opc-paperclip project workspace set --repo owner/repo --mode shared_workspace --shared-concurrency serialize'
docker compose exec -T -u 10000 hermes sh -c 'export PAPERCLIP_API_KEY="$(cat /opt/data/profiles/agt-scientist/.paperclip-api.key)" && exec opc-paperclip project workspace reset --repo owner/repo --lane engineering'
docker compose exec -T -u 10000 hermes sh -c 'export PAPERCLIP_API_KEY="$(cat /opt/data/profiles/agt-scientist/.paperclip-api.key)" && exec opc-paperclip project workspace reset --project-id <prototype-project-id> --lane prototype'
```

Prototype projects use local-path primary workspaces, so do not use the
`--repo owner/repo` form for their reset. Obtain the exact
`<prototype-project-id>` from the Paperclip project listing or project show
response, then pass it with `--project-id`. The engineering repo reset above
remains the canonical form.

The exact managed lane defaults are:

| Lane | Project mode | Strategy | Same-project concurrency |
|---|---|---|---|
| Fullstack Engineer | `isolated_workspace` | `git_worktree` | Separate worktrees may run concurrently |
| Prototyper | `shared_workspace` | `project_primary` | `serialize` per prototype project |
| Scientist | Unchanged | Unchanged | Unchanged |

Fullstack Engineer `maxConcurrentRuns` is **4 globally per agent**, not four
per project. A direct operator `set` is an override and a direct `reset`
restores 4; bootstrap preserves explicit overrides. The supported project
modes are `shared_workspace`, `isolated_workspace`, `operator_branch`, and
`adapter_default`. Changing engineering to a shared checkout risks concurrent
ticket mutations unless serialized; changing a prototype to isolation detaches
changes from its canonical preview workspace. Missing or ambiguous
`owner/repo` identity must stop for clarification, and a memory recall never
authorizes a mutation.

Verify / troubleshoot:

```bash
docker compose exec -u root paperclip sh -c '. /usr/local/bin/opc-gh-seed.sh && opc_gh_seed && gh auth status && ssh -F /creds/ssh/config -T git@github.com'
docker compose exec frontdoor cat /opt/data/issue-watchers/watcher.log
```

- `sweep: no companyId from /agents/me` in watcher.log → either
  `/keys/paperclip-api.key` missing/stale in the `opc-keys` volume (wrong
  scope, or the volume predates the paperclip-bootstrap), or the
  private-hostname guard blocked the call — `PAPERCLIP_ALLOWED_HOSTNAMES` in
  `.env` must contain `paperclip` (internal docker DNS name) plus any LAN IP
  you access the board from. `docker compose up -d paperclip` after changes.
- `Hostname 'X' is not allowed for this Paperclip instance` (browser/API from
  a LAN IP) → add X to `PAPERCLIP_ALLOWED_HOSTNAMES` in `.env`
  (comma-separated), then `docker compose up -d paperclip`.
- `gh auth status` fails → after `down -v` + `up -d` the `host-sync`
  one-shot re-syncs automatically; if host credentials changed instead, re-run
  `scripts/sync-gh-creds.sh` (`docker compose restart frontdoor hermes
  paperclip` re-applies key perms).

## Local assets for Paperclip Git worktrees

Use this for large, private input files that don't belong in Git. Only trusted
local tasks using the project's default Git worktree source are supported.

On an existing deployment, install the overlay and recreate the Paperclip
service to mount the new volume (this does not change the upstream pin):

```sh
scripts/prepare.sh
docker compose up -d --build --no-deps paperclip
```

From the **host** checkout, import explicitly named files/directories. The
command streams their contents into an isolated helper; it never mounts or
removes your host originals. `docker compose` must resolve the intended
project and its `opc-assets` volume and Paperclip image must already exist.

```sh
./scripts/opc-assets import champi-survivor \
  "$HOME/champi-survivor-worktrees/_shared/assets" Data game
./scripts/opc-assets list champi-survivor
```

Commit `.worktree-assets.json` in the project repo with the **printed** digest,
`version: 1`, `store: "champi-survivor"`, and entries `Data → Data` (`link`)
and `game → game` (`clone`); see the [complete JSON](docs/superpowers/specs/2026-11-18-worktree-assets-design.md#專案端契約).
Commit `/assets/` and `/.worktree-assets-state/` in the root `.gitignore`.
Install the [thin provision wrapper](patches/paperclip/worktree-assets/provision-worktree.sh)
as `scripts/provision-worktree.sh` in the project's source checkout, or
combine it with the project's existing provision command. Putting the wrapper
only on a task branch won't activate the default hook. Existing host-created
asset directories are not adopted; use a fresh Paperclip execution worktree.
Projects without a manifest get no worktree files.

Paperclip provisions automatically on eligible create/reuse. To diagnose or
re-initialize an existing worktree, use its container path:

```sh
docker compose exec -T -u node -w "$WORKTREE_CWD" paperclip worktree-assets status
docker compose exec -T -u node -w "$WORKTREE_CWD" paperclip worktree-assets init
```

No import means an empty named volume and a small CLI in the image, not a
reserved asset allocation. `WORKTREE_ASSETS_ENABLED=false` plus
`docker compose up -d --no-deps paperclip` pauses future provisioning without
deleting anything. Re-enable the same way. Keep
`PAPERCLIP_GIT_CACHE_EXPIRATION_ENABLED=false` and
`PAPERCLIP_GIT_RESTORE_POINTS_ENABLED=false`; `.gitignore` is not a backup
exclusion on newer Paperclip versions. The ordinary terminal reaper is not
disabled. The default `clone` requires reflinks; set
`WORKTREE_ASSETS_ALLOW_FULL_COPY=1` only after budgeting a full clone per
worktree. The shared mount is read-only, **not** an access boundary between
projects in the same container.

Each imported revision occupies storage. Keep a backup of the exact source
directory selection: reimporting it must print the same digest. During a
maintenance window, stop provisioning/consumers and finish any in-flight
imports first. Once the backups and all supported refs/reopenable workspaces
are accounted for, retire an exact published revision:

```sh
./scripts/opc-assets retire champi-survivor "$REVISION"  # full sha256:…; interactive
```

Project deletion does not retire assets. If unsure which refs can be reopened,
keep the revision. A killed import can leave `.staging/<token>` in the volume;
the host command logs the exact Compose project, volume and token before
transfer. After independently confirming that no import is active, use that
exact volume and the image resolved for that Compose deployment:

```sh
docker run --pull=never --rm --network none --user node \
  --mount "type=volume,source=$volume,target=/opt/opc-assets,volume-nocopy" \
  --entrypoint /usr/bin/python3 "$image_id" \
  /usr/local/lib/opc-assets/asset-store.py cleanup "$token"
```

Use the recorded volume name and 32-character token; verify the volume exists
and has `com.docker.compose.volume=opc-assets` before running Docker (Docker
otherwise creates a misspelled named volume). The image ID is from
`docker image inspect --format '{{.Id}}'` on the configured `paperclip` image.
A killed host command can also leave a stopped volume holder: list created
containers with `docker ps -a --filter status=created --filter "label=opc.assets.volume-holder=$project"`.
After verifying no command is still active, remove only that abandoned holder
by container ID with `docker rm`. This does not remove the named volume.
If retirement reported a failed deletion after moving the revision into
`.retired/`, it is already unavailable; remove only the exact leftover path
reported by the command during maintenance. Never clear the whole volume.

## Event bridge & autonomy control (OPC)

`paperclip`（service identity）＋ `event-bridge`（sidecar）把 Paperclip 的工作事件
送到原始 Buzz thread，並把「誰可以自主到什麼程度」變成可查詢、可撤銷、重啟後仍生效的政策。

### 它是什麼

| 元件 | 作用 |
|---|---|
| `event-bridge` (compose service) | 輪詢 `issues?updatedSince`、run 失敗、健康訊號；寫 sqlite outbox；以 `paperclip.nsec` 發佈帶 `opc-event` tag 的訊息；提供內部 read/control API (`:8645`, 不對外) |
| `paperclip` Buzz 身分 | `/keys/paperclip.nsec|.pub`（600, `buzz-keys` one-shot 產生）；kind:0 名稱 `paperclip`；**不加入頻道、不發 kind:10100**，所以不會被當成可驅動的 agent |
| `opc-control.key` | bridge read/control API 的 bearer key（600）；frontdoor 會鏡像到 `$HERMES_HOME/.opc-control.key` |
| `opc-event-state` volume | cursor / outbox / policy / mandate / audit。Policy Configuration，不是工作狀態 |

### 操作

```bash
docker compose exec event-bridge python3 -m opc_bridge.cli policy --track lab
docker compose exec event-bridge python3 -m opc_bridge.cli state
docker compose exec event-bridge python3 -m opc_bridge.cli events --limit 20
docker compose exec frontdoor opc-paperclip labels ensure
```

控制指令（`!opc ...`）**只**在控制頻道被承認。bridge 首次啟動會解析或建立名為
`opc-control` 的 open 頻道；設定 `OPC_CONTROL_CHANNEL=<uuid>` 可指定別的。owner 必須
自己加入該頻道（授權需要真人的簽名），然後在那裡發：

```
!opc force-stop run <run-id> [原因]
!opc pause lab | pause core
!opc resume lab | resume core
!opc allocate core=100 lab=0
!opc mandate grant project=<project-id> track=lab style=exploration followups=on expires=2026-12-01
!opc mandate revoke <mandate-id>
```

每一道變更都需要 `authorization_event_id`（那道訊息的 event id）。bridge 會驗作者 =
`BUZZ_ACP_AGENT_OWNER`、15 分鐘新鮮度、**指令動詞與參數都由 bridge 自己組出來比對**（不是
呼叫端提供的文字）、以及一次性使用。所以 `!opc force-stop run A` 不能用來停 run B，
空的指令也不會授權任何事；API key 本身不是授權。

被接受的文法（參數要逐字出現在訊息裡）:

| 動作 | 訊息必須包含 |
|---|---|
| force stop | `!opc force-stop run <run-id>` |
| 配比 | `!opc allocate core=<n> lab=<m>` |
| mandate 授予 | `!opc mandate grant project=<id>\|track=<core\|lab> style=<blueprint\|exploration> followups=<on\|off>` |
| mandate 撤銷 | `!opc mandate revoke <mandate-id>` |
| override | `!opc override <scope-id> <key>` |
| 補發歷史 | `!opc backfill <ISO-8601>` |

```bash
# 由 ops 直接執行（同一個驗證路徑；示例：授權後的 force stop）
docker compose exec event-bridge python3 -m opc_bridge.cli force-stop \
  --run <run-id> --command '!opc force-stop run <run-id>' --auth-event <event-id>
```

### 政策與配比

- 優先序：hard safety (10) > operator override (20) > mandate (30) > adaptive (40) > default (50)；
  同級 project > track > company，再比新，最後取較嚴格者。
- Track 綁 agent 群：Core = `role:engineer`，Lab = `Prototyper` + `Scientist`。
  `Core 100% / Lab 0%` 會 `PATCH` Lab agents `status=paused`：新 wake/claim 被擋、在跑的 run 繼續、
  重啟後仍有效；已排隊未開始的 run 會被 Paperclip 取消並回報。解鎖要人下指令。
- 非零配比是近似值：依 `OPC_SLOT_BUDGET` 分配 `maxConcurrentRuns`，並寫
  `metadata.opcBridgeAllocation`（`opc-paperclip agent concurrency show` 會顯示 `bridge_adaptive`）。
- **Adaptive 調整**：每 5 分鐘用最近 60 分鐘的 run 時數算 core/lab 實測比例；
  樣本不足（<5 個 run 或少於 600 秒）就不動作；實測與目標差距 >15 點且持續 30 分鐘，
  才往實測方向移**一格**。永遠不會把某一軌調到 0（只有 operator 能暫停），
  而且只要存在 operator 設定的 allocation 就完全不動作。目前量測與決策可從
  `opc-control state` 的 `adaptive` 欄位看到。
- 建立 ticket 前 `opc-paperclip` 會查 `track_locked` 並以 exit 3 拒絕鎖定的 track。

### 健康監控

`>OPC_SLOW_SECONDS`（900s）沒有進展 = slow；`>OPC_STALL_SECONDS`（1800s）且
`outputSilence.level` 異常 = suspected_stalled；**真正的**不一致才叫 lost：issue 終結超過
`OPC_TERMINAL_GRACE_SECONDS`（120s）而 run 仍無輸出地活著、agent 已暫停但 run 仍在跑、或 run
已標記 finishedAt 卻仍是 running。ticket 收尾時 run 多跑幾秒是 Paperclip 的正常順序，不算異常。
沒有 pid 且沒有訊號 = unknown（會說「無法確認」）。
第一次異常通知，之後每 `OPC_HEALTH_REMINDER_SECONDS`（1800s）提醒一次，恢復時一則 recovered。
**任何情況都不會自動終止 run。**

### 既有安裝升級

```bash
scripts/prepare.sh
docker compose build event-bridge buzz frontdoor
docker compose up -d --force-recreate buzz-keys   # 產生 paperclip.nsec/pub + opc-control.key
docker compose up -d event-bridge buzz frontdoor hermes
docker compose exec event-bridge python3 -m opc_bridge.cli state
```

首次啟動不會重播歷史（既有終態 ticket 記為已觀察），需要時明確補：
`... cli backfill --since <ISO> --command '!opc backfill' --auth-event <id>`。

### 常見失敗

| 症狀 | 原因 / 處理 |
|---|---|
| `relay error 404: no community is configured for this host` | `BUZZ_RELAY_URL` 的 host 與 community 綁定不一致；bridge 必須用與 frontdoor 相同的值 |
| 事件一直 `pending`, `restricted: not a channel member` | 原頻道是 private；把 `paperclip` 加進該頻道，或設 `OPC_EVENT_FALLBACK_CHANNEL` |
| `403 not_found` / `wrong_author` | 指令必須由 owner 在控制頻道發出，且 `--auth-event` 要是**那道訊息**的 id |
| 控制頻道不存在 | `OPC_CONTROL_CHANNEL` 未設且自動建立失敗；看 `docker compose logs event-bridge` |

## Nix-based persistent tools (hermes, buzz, paperclip — OS level)

Install more tools (survives `compose down/up`, recreates, and image rebuilds):

```bash
docker compose exec hermes    nix profile add nixpkgs#<tool>
docker compose exec buzz      nix profile add nixpkgs#<tool>
docker compose exec frontdoor nix profile add nixpkgs#<tool>
docker compose exec -u root paperclip nix profile add nixpkgs#<tool>
```
Each boot self-heals: if the profile ever loses the preinstalled tools, the
entrypoint re-adds them automatically.

### Checking and upgrading the Nix seed

Use the separate Nix report rather than `scripts/outdated.sh`:

```bash
scripts/nix-outdated.sh       # inspect the live nix-daemon and root profile
scripts/nix-outdated.sh --skip-runtime  # source pins only; no Docker access
```

The report is read-only. It checks the Nix installer version, the pinned
nixpkgs revision against `NIXPKGS_CHANNEL` (default `nixos-unstable`), that the
Dockerfile and daemon declarations agree, and—unless skipped—that the live
root system profile uses the declared seed revision. It intentionally does
not inspect or change the agent-owned profile behind `nix-add`.

In live mode the table also has one row per declared Nix seed attribute
(`ripgrep`, `jq`, `fd`, `htop`, `bat`, `just`, `mise`, `gh`, `procps`,
`iproute2`, `lsof`, `postgresql`, and `valkey`). `current` is evaluated from
the revision recorded by the live root profile; `latest` is evaluated from
the candidate channel revision. A `newer` package row means that the channel
would change that package, while `-` means its version is unchanged. The
separate `nix` and `live-nix` rows remain the Nix executable check; `omp` is
not a Nix seed package and is reported by the mise-managed runtime procedure
below. Package evaluation failures are reported as `?` and exit `2`, never as
a clean result. `--skip-runtime` prints package rows as `skipped`.

Exit status is `0` for a current, aligned report, `1` when a newer input or
runtime/seed drift needs action, and `2` when the report is incomplete or the
two seed declarations disagree. The default check requires the stack to be up;
use `--skip-runtime` before startup.

The intended upgrade order is runtime first, seed second:

1. Run `scripts/nix-outdated.sh` and choose a nixpkgs revision from its
   report.
2. Replace `<tested-revision>` in the printed root-profile migration block,
   then run that block as root in `nix-daemon`. It removes and re-adds only the
   declared seed tools; packages installed through `nix-add` are untouched.
3. Run the normal stack verification, especially `tests/connectivity.sh` and
   the tool/runtime smoke checks relevant to the change.
4. After the runtime is known good, copy the tested nixpkgs revision into both
   `patches/nix-seed/Dockerfile` and
   `patches/nix-seed/opc-nix-daemon.sh`, then rebuild the seed and service
   images.

Rebuilding does not rewrite an existing `opc-nix` volume, which is why the
live profile upgrade comes first. The daemon's boot repair is
install-if-missing, not version reconciliation. If the re-add fails, restore
the previous profile generation before retrying:

```bash
docker compose exec -u root nix-daemon \
  /nix/var/nix/profiles/default/bin/nix profile rollback \
  --profile /nix/var/nix/profiles/per-user/root/profile
```

Changing the Nix executable version itself is separate from changing the
nixpkgs packages: it is installed into the seed image and copied into the
volume, so review the `nix` and `live-nix` rows independently.

`omp` (Oh My Pi) — the Paperclip executor agent runtime — is mise-managed:
the entrypoint installs the prebuilt `github:can1357/oh-my-pi@19.4.1` into each
`*-mise` volume on first boot (and re-adds it if missing). The nix derivation
can't build in image environments (bun EPERM), so omp is not part of the nix
seed. It runs as the `Fullstack Engineer` agent via the claude_local adapter
with `agentCommand: "omp acp --yolo"`.

The entrypoint check is **install-if-missing, not reconcile** — bumping the pin
in `patches/*/opc-mise-seed.sh` only affects volumes that are still empty, so an
already-running stack has to be upgraded explicitly. Zero rebuild: upgrade all
five running surfaces. Buzz, frontdoor, Hermes, and Paperclip each persist
`/opt/mise` in a named volume. Hermes dashboard currently does not: its mise
install lives in the container layer, so repeat the command after recreating
that container until its image has been rebuilt with the new bootstrap pin.

```bash
for c in buzz frontdoor hermes hermes-dashboard paperclip; do
  docker compose exec -T -u root "$c" mise use -g github:can1357/oh-my-pi@19.4.1
done
for c in buzz frontdoor hermes hermes-dashboard paperclip; do
  echo -n "$c: "; docker compose exec -T "$c" omp --version
done
```

Use `mise use -g` rather than `mise install` — only `use` rewrites the pin in
`/opt/mise/config/config.toml`, so the version survives the next boot instead of
being shadowed by the old global.

This changes the version selected for new omp invocations; it does not restart
an already-running agent. Keep the old mise install until verification is
complete. To roll back, select the previously installed version with the same
`mise use -g` command.

Search: `nix search nixpkgs <name>`. Wipe a store: `docker volume rm opc_hermes-nix`.

## Isolation & privileges

- Containers run as **root** where the app tolerates it (buzz, frontdoor,
  hermes PID1); paperclip keeps its upstream `node`-user model (use
  `docker compose exec -u root paperclip bash` to tinker as root).
- Nothing is mounted from the host except named volumes inside this compose
  project. No `privileged`, no host pid/net mounts — container root cannot
  touch the host.
- All data (DBs, home dirs, git repos, keys) lives in the named volumes at
  the bottom of `docker-compose.yml`.

## Ports

| Port | Service |
|---|---|
| 3000 | Buzz relay (WS + REST + web UI) |
| 3100 | Paperclip (API + UI) |
| 8420 | TencentDB memory-core |
| 8125 | TencentDB panel UI |
| 8424 | TencentDB knowledge service |
| 8096 | TencentDB proxy |
| 8642 | Hermes API server |
| 9119 | Hermes dashboard |
| 21000-21011 | Prototype / devenv HTTP previews (`DEVENV_HTTP_BIND`) |
| 21012-21015 | Ticket previews (`OPC_PREVIEW_PORT_BASE`/`_END`, same bind) |
| 23000-23015 | podenv leases (127.0.0.1 only — operator/client access; see below) |

## Useful commands

```bash
docker compose ps                     # status
docker compose logs -f <service>      # logs
docker compose down                   # stop (volumes persist)
docker compose down -v                # DANGER: wipe all data
docker compose exec hermes hermes --help
docker compose exec frontdoor hermes --version
```

## devenv — shared backends (postgres, valkey, RabbitMQ, S3)

`devenv` is the shared, multi-tenant lane: one PostgreSQL 18 + pgvector server,
one Valkey 9.1 server, one RabbitMQ 4.3 broker, and one Silo S3 server. Each
lease gets backend-specific credentials; RabbitMQ uses one untagged user and
one vhost. Applications read the workspace `.env`; nothing else knows devenv
exists.

Provision is opt-in per backend. Default remains `postgres,valkey`:

```bash
docker compose exec -u node paperclip devenv provision demo --with rabbitmq
docker compose exec -u node paperclip devenv provision demo --with s3
docker compose exec -u node paperclip devenv provision demo --with postgres,rabbitmq,s3
docker compose exec -u node paperclip devenv list
docker compose exec -it paperclip devenv release demo
```

`devenv list` shows the S3 bucket and RabbitMQ vhost from the control registry;
it does not contact either optional backend. Leases therefore stay visible
when Silo or RabbitMQ is down. Host S3 inspection uses the tenant `.env`
with the loopback endpoint substituted:

```bash
docker compose exec -u node paperclip devenv provision demo --with s3 --env-file /tmp/demo.env
docker compose exec -u node paperclip cat /tmp/demo.env
# from the host, using the same credentials but the host-reachable endpoint:
set -a; . /tmp/demo.env; set +a
AWS_ENDPOINT_URL="http://127.0.0.1:${DEVENV_S3_PORT:-9002}" \
  mc alias set demo "$AWS_ENDPOINT_URL" "$AWS_ACCESS_KEY_ID" "$AWS_SECRET_ACCESS_KEY" --api S3v4 --path on
mc ls "demo/$S3_BUCKET"
# or with aws-cli:
AWS_ENDPOINT_URL="http://127.0.0.1:${DEVENV_S3_PORT:-9002}" aws --endpoint-url "$AWS_ENDPOINT_URL" s3 ls "s3://$S3_BUCKET"
```

RabbitMQ writes `AMQP_URL`. From the host, keep its tenant credentials and
vhost but replace `devenv-rabbitmq:5672` with
`127.0.0.1:${DEVENV_RABBITMQ_PORT:-5673}`. The management API is not published.
Vhosts isolate connections, names, permissions, queues, exchanges, bindings,
and messages; they do not isolate CPU, RAM, disk, or broker failures.

`devenv release demo` drops the RabbitMQ vhost and user, force-deletes all
objects in `devenv-demo`, then removes the S3 bucket, IAM user, and policy.
It is operator-only and remains manual — no GC, no idle expiry.

When RabbitMQ and S3 were first added, the existing deployment needed no
migration script; it rebuilt Paperclip so it carried the new provider/client,
then started both backends (the later move to Silo does need steps — see the
next section):

```bash
scripts/prepare.sh
docker compose up -d --build paperclip
docker compose up -d devenv-s3 devenv-rabbitmq
```

### Existing machine: S3 → Silo (once)

`minio/minio` and `minio/mc` are gone from Docker Hub, so `buzz-minio`,
`buzz-minio-init`, `devenv-s3` and Paperclip's `minio-client` stage now run
`pgsty/silo` / `pgsty/mc`, pinned to Buzz upstream (pin policy and future bumps:
[docs/agents/build-and-upgrades.md](docs/agents/build-and-upgrades.md)). A clean
machine needs nothing here. On a machine that already ran the old images:
`buzz-miniodata` keeps its name and Silo opens it in place (Silo keeps
MinIO's `.minio.sys` / `xl-single` layout; the backups below are the safety
net); `devenv-s3` moves to a **new** volume, `devenv-s3-silo-data`, because
Silo cannot read RustFS's on-disk format. The old `devenv-s3-data` is never
deleted automatically.

Run every block from the repo root, in one shell, after checking out the new
code. **1. Precondition** — no devenv lease may own a bucket, or that lease
comes back as an empty bucket after reprovision (proceed only if you accept
that explicitly):

```bash
. scripts/load-env.sh && opc_load_env .env
P="${COMPOSE_PROJECT_NAME:-opc}"
BUCKET="${BUZZ_S3_BUCKET:-buzz-media}"
SILO=$(grep -m1 -oE 'pgsty/silo:[^ ]+' docker-compose.yml)
MC=$(grep -m1 -oE 'pgsty/mc:[^ ]+' docker-compose.yml)
docker compose exec -T devenv-pg psql -U postgres -d devenv_control -tAc \
  "SELECT count(*) FROM devenv_tenant WHERE s3_bucket IS NOT NULL"   # must print 0
```

**2. Backups.** The old images cannot be pulled any more — the local cache is
the only copy, so save it first (check the digests match:
`minio/minio@sha256:14cea493…`, `minio/mc@sha256:a7fe349e…`,
`rustfs/rustfs@sha256:800cf3f3…`). The Buzz media copy runs while
`buzz-minio` is still up; `backup-volumes.sh buzz` then stops the whole buzz
component.

```bash
BK="backups/s3-silo-$(date +%Y%m%dT%H%M%S)"; (umask 077; mkdir -p "$BK")
for i in minio/minio:latest minio/mc:latest rustfs/rustfs:1.0.0-rc.3; do
  docker image inspect --format '{{index .RepoDigests 0}}' "$i"
done
docker save -o "$BK/images-old.tar" minio/minio:latest minio/mc:latest rustfs/rustfs:1.0.0-rc.3
docker pull "$SILO" && docker pull "$MC" && docker save -o "$BK/images-new.tar" "$SILO" "$MC"
git log -n1 --format=%H -S'image: minio/minio:latest' -- docker-compose.yml > "$BK/silo-commit"
# keep the current Paperclip image: its Dockerfile pins minio/mc by digest, which
# can no longer be pulled, so the old image cannot be rebuilt — only re-tagged
docker tag "${IMAGE_PREFIX:-opc}/paperclip:local" "${IMAGE_PREFIX:-opc}/paperclip:rollback-pre-silo"

# logical copy of Buzz media + key/size/etag manifest + anonymous policy
mkdir -p "$BK/buzz-media"
docker run --rm --network "container:$(docker compose ps -q buzz-minio)" \
  -e AK="$BUZZ_S3_ACCESS_KEY" -e SK="$BUZZ_S3_SECRET_KEY" -e B="$BUCKET" \
  -v "$PWD/$BK":/bk --entrypoint sh "$MC" -c '
    mc alias set old http://127.0.0.1:9000 "$AK" "$SK" >/dev/null &&
    mc mirror "old/$B" /bk/buzz-media &&
    mc ls --recursive --json "old/$B" > /bk/buzz-media.before.json &&
    mc anonymous get "old/$B"'                    # expect: private

bash .claude/skills/upgrade-opc-stack/scripts/backup-volumes.sh buzz "$BK/volumes" minio silo

docker compose stop devenv-s3
docker run --rm -v "${P}_devenv-s3-data":/data:ro -v "$PWD/$BK":/bk alpine:3 \
  tar czf /bk/devenv-s3-data.tar.gz -C /data .
(cd "$BK" && sha256sum images-*.tar devenv-s3-data.tar.gz > s3-silo.sha256 && sha256sum -c s3-silo.sha256)
(cd "$BK/volumes" && sha256sum -c manifest.sha256)
```

**3. Apply.**

```bash
scripts/prepare.sh
docker compose build paperclip
docker compose up -d --force-recreate buzz-minio buzz-minio-init devenv-s3
docker compose up -d        # everything the backup stopped, plus the new paperclip
```

**4. Verify.** All three gates green, every old media entry still present
and unchanged (key, size, etag), and the bucket still `private`. New keys are
expected: the relay writes fresh `probe/` and `packs/` objects when it
restarts, so a plain `diff` would report a false change. Then upload and
download one file through Buzz.

```bash
tests/s3-pins.sh --pull
tests/connectivity.sh
tests/devenv-s3.sh
docker run --rm --network "container:$(docker compose ps -q buzz-minio)" \
  -e AK="$BUZZ_S3_ACCESS_KEY" -e SK="$BUZZ_S3_SECRET_KEY" -e B="$BUCKET" \
  -v "$PWD/$BK":/bk --entrypoint sh "$MC" -c '
    mc alias set new http://127.0.0.1:9000 "$AK" "$SK" >/dev/null &&
    mc ls --recursive --json "new/$B" > /bk/buzz-media.after.json &&
    mc anonymous get "new/$B"'                    # expect: private
for f in before after; do jq -r '[.key,.size,.etag]|@tsv' "$BK/buzz-media.$f.json" | sort > "$BK/buzz-media.$f.tsv"; done
comm -23 "$BK/buzz-media.before.tsv" "$BK/buzz-media.after.tsv"   # must print nothing: no old entry missing or changed
```

**5. Remove the old devenv volume** — only after step 4 is green, and only
if its tar exists. Keep `$BK`.

```bash
[ -s "$BK/devenv-s3-data.tar.gz" ] && docker volume rm "${P}_devenv-s3-data"
```

**6. Rollback** (if step 3 or 4 fails). Swapping the image back is **not**
enough: Silo may rewrite `.minio.sys`, and the old binary is not guaranteed to
read it, so restore the `buzz-miniodata` tar as well. Media uploaded after the
cutover is lost. This restores only `buzz-miniodata`; `restore-volumes.sh buzz`
would also roll back the relay database and keys. Only `buzz-minio` mounts that
volume, so the relay stays up (stopping `buzz` alone would strand `frontdoor`,
which lives in its netns). Paperclip is **not** rebuilt: the old Dockerfile's
digest-pinned `minio/mc` is unpullable, so the image saved in step 2 is
re-tagged instead — and `scripts/prepare.sh` is not needed, since nothing is
built.

```bash
docker compose stop buzz-minio buzz-minio-init devenv-s3
docker run --rm -v "${P}_buzz-miniodata":/data -v "$PWD/$BK/volumes":/bk:ro alpine:3 \
  sh -c 'find /data -mindepth 1 -maxdepth 1 -exec rm -rf -- {} + && tar xzf /bk/buzz-miniodata.tar.gz -C /data'
docker load -i "$BK/images-old.tar"
docker tag "${IMAGE_PREFIX:-opc}/paperclip:rollback-pre-silo" "${IMAGE_PREFIX:-opc}/paperclip:local"
git checkout "$(cat "$BK/silo-commit")^" -- docker-compose.yml patches/paperclip/Dockerfile
# if step 5 already ran, recreate the old devenv volume from its tar:
docker volume inspect "${P}_devenv-s3-data" >/dev/null 2>&1 || {
  docker volume create --label com.docker.compose.project="$P" \
    --label com.docker.compose.volume=devenv-s3-data "${P}_devenv-s3-data" >/dev/null
  docker run --rm -v "${P}_devenv-s3-data":/data -v "$PWD/$BK":/bk:ro alpine:3 tar xzf /bk/devenv-s3-data.tar.gz -C /data; }
docker compose up -d --force-recreate buzz-minio buzz-minio-init devenv-s3 paperclip   # no --build
docker compose up -d
tests/connectivity.sh
```

The `git checkout` leaves the two files modified in the working tree; that is
the rolled-back state until the cutover is retried. While rolled back, never
`--build paperclip`: the old Dockerfile no longer builds anywhere. Keep the
`paperclip:rollback-pre-silo` tag until the cutover has succeeded.

## podenv — nested container leases

`devenv` above is the shared, multi-tenant, modern lane. `podenv` is the other half — **a whole container,
all yours**, from any OCI image — for the cases devenv structurally cannot
serve: a daemon that refuses to be multi-tenant, or a version so old it only
exists as an image (MySQL 5.7, Postgres 9.6, …). It runs a rootless `podman`
daemon nested inside the `podenv` service container (docker-in-docker is not
used or needed).

devenv usage details live in the `devenv` agent skill (`patches/paperclip/skills/devenv/SKILL.md`)
and in `AGENTS.md` 架構; operator commands for list/release are shown above.

**Always try devenv first.** The CLI enforces this mechanically: asking
podenv for a postgres/pgvector/valkey/redis/RabbitMQ image (by name, tag,
digest, or registry alias) is refused with the devenv command to run instead.
S3 image families (`s3`, `minio`, `rustfs`, `silo`) are likewise routed to
`devenv provision --with s3`.
Common commands (run inside the `paperclip` container, same as `devenv`):

```bash
docker compose exec paperclip podenv list             # every lease: image, port, variable, idle time, disk usage
docker compose exec paperclip podenv provision <key> --image <ref> --port <n> [flags]   # idempotent — safe to re-run
docker compose exec paperclip podenv release <key>    # DESTROYS the container AND its data volume — operator decision only, no gc
```

A worked example — MySQL 5.7, which is exactly what this lane exists for.
**Pass `--env-file` explicitly when running this by hand as the operator**:
`podenv provision` defaults to `$PWD/.env`, and `docker compose exec`'s
working directory in the `paperclip` container is `/app` — the SAME
`.env` paperclip's own server loads at startup (`server/src/config.ts`,
`override: false`). Writing into it here would sit there silently until the
next rebuild discards it; point `--env-file` at wherever you actually want
the connection string instead:

```bash
docker compose exec paperclip podenv provision legacy-erp --image mysql:5.7 --port 3306 \
  --password-env MYSQL_ROOT_PASSWORD --env MYSQL_DATABASE=erp \
  --as MYSQL_URL --url 'mysql://root:{{password}}@{{host}}:{{port}}/erp' \
  --env-file /tmp/legacy-erp.env
```

**Connecting a client from the host**: leases publish on
`127.0.0.1:23000-23015` (same operator-only stance as devenv-pg's
127.0.0.1:5433) — run `docker compose exec paperclip podenv list` to see which
port a given lease landed on, never hardcode one.

**Changing `PODENV_MEM_LIMIT`** (the whole lane's memory cap — there is no
per-lease `--memory`, see below) takes effect with `docker compose up -d
podenv`; no rebuild needed.

**Changing the port range** (`PODENV_PORT_BASE`/`PODENV_PORT_COUNT`/
`PODENV_PORT_RANGE_END` — keep base below 32768, the kernel ephemeral range)
requires **recreating** the `podenv` container: `docker compose up -d
--force-recreate podenv`, because Docker fixes published ports at
container-create time, same as devenv's preview-port range.

**Requirement: `/dev/net/tun` on the host.** The `podenv` service declares
`devices: [/dev/net/tun]`, and if the host does not have that device (the
`tun` kernel module is not loaded), `docker run --device /dev/net/tun` fails
at **container creation** — measured: `error gathering device information`.
This is not a graceful degradation; `podenv` does not start at all, and
`docker compose up` / `scripts/setup.sh` (which runs under
`set -euo pipefail`) exits non-zero for it. If that happens:

- load the `tun` module (`modprobe tun`) and re-run `docker compose up -d podenv`, or
- if you do not want this lane, remove the `podenv` service from
  `docker-compose.yml` (and drop the `opc-podenv-sock` mount from `paperclip`)
  — the rest of the stack does not depend on it (invariant 8).

**Troubleshooting** — start here:

```bash
docker compose exec podenv cat /run/podenv/diagnosis
```

Three measured gotchas worth knowing before you dig further:

- `podman run --memory` on a lease is silently ignored in this topology
  (`memory.max` stays `max`, zero warnings). The only working knob is the
  lane-wide `PODENV_MEM_LIMIT` above.
- A lease that looks `Up` in `podman ps` may not actually be serving — a
  stale recorded state after the `podenv` service itself restarted. `provision`
  and the boot-time restore both probe the lease directly rather than trust
  that state; if a lease seems dead despite showing `Up`, re-run `provision`
  rather than assuming it is fine.
- `--netns host` leases (used when pasta cannot run an image) have no port
  remapping — `--port` must be the port the client actually connects to, and
  a daemon that defaults to a different internal port (e.g. `traefik/whoami`
  defaulting to 80) will run but never answer on the leased port.

See `docs/superpowers/specs/2026-08-22-podenv-nested-container-lease-design.md`
for the full design and the measurements behind these rules, and the
`podenv` skill (`patches/paperclip/skills/podenv/SKILL.md`) for the complete
CLI reference agents use.

## Known limitations
- Hermes has no first-class omp dispatch; omp is reachable through Hermes'
  bash tool as a normal CLI (see AGENTS.md for the Paperclip↔omp ACP route).
- The TencentDB `MemoryKnowledge/Dockerfile` is broken upstream at v2.0.0
  (missing `docker/entrypoint.sh`); this stack uses the supported
  `deploy/panel-knowledge-combined` image for the hub instead.
- Buzz has no web chat UI; conversation happens in the Buzz desktop/mobile
  clients against this relay.

## Fresh-install rehearsal (`tests/fresh-install.sh`)

The acceptance condition for this repo is the open-box one: a clean machine
does `git clone` → `scripts/setup.sh` and gets a fully working stack, with no
migration script and no manual step. `tests/audit-bootstrap.sh` checks that
claim **statically** — it greps `patches/` and `docker-compose.yml` and
confirms every piece of state names an automatic, idempotent producer. That is
evidence, not proof: it cannot see a producer that is never invoked, one that
exits 0 having done nothing, or one that writes the wrong value.

`tests/fresh-install.sh` is the proof. It is the **only** thing in this
repo that actually performs the open-box install, and it does it *beside* the
live stack rather than on top of it — `docker compose down -v` here would
destroy the real community, board, memories, prototypes and leases.

```bash
tests/fresh-install.sh             # rehearse, then tear down
tests/fresh-install.sh --keep      # leave it up to poke at
tests/fresh-install.sh --dry-run   # guards + clone + .env, no build
tests/fresh-install.sh --clean     # remove a leftover rehearsal
```

What it does: clones this repo at `HEAD` into `/tmp/opc-fresh-install`
(`--root` to move it), gives the clone its own compose project
(`opc-rehearsal`), its own image prefix, every published port offset by
`+1000` and its own Buzz relay, runs `scripts/setup.sh`, then runs
`tests/audit-bootstrap.sh`, `tests/connectivity.sh` and `tests/scientist.sh` **from
the clone**. On failure it leaves the stack up for diagnosis and tells you how
to remove it; a re-run dismantles the previous one first, so it is safe to run
twice.

Cost: expect roughly 20–40 minutes on the first run (all images built, an
empty nix store seeded, four empty mise volumes populated — the layer cache is
shared with the live stack, the volumes are not), about 10 GB of docker
volumes and ~2 GB of scratch clone. Note `/tmp` is tmpfs on many systems, so
that 2 GB is RAM; pass `--root` a disk path if that is tight. A repeat run is
much shorter (~10 minutes here) because the teardown keeps the rehearsal
images — measured at ~1.5 GB on top of the existing store, since nearly every
layer is shared. `--clean` deletes those too.

Two things it deliberately does not do:

- **Submodules are fetched from the local `upstream/<proj>` checkouts, not
  from GitHub.** Several GB per rehearsal would make it a test nobody runs,
  and the subject is our scripts and compose reaching a working state from
  empty, not GitHub's availability. The pinned SHAs are still what gets
  checked out. The trade: it will **not** catch a submodule tag that has
  disappeared upstream (deleted repo, retagged release, force-pushed history)
  — that failure only shows up in a genuine clone from GitHub.
- **The host's Claude credential is not shared.** The OAuth refresh token in
  `~/.claude/.credentials.json` is single-use, so a second stack refreshing it
  would invalidate the host's login; the rehearsal binds an empty throwaway
  file via `CLAUDE_CREDENTIALS_FILE` instead. `~/.ssh`, `~/.config/gh` and
  `~/.gitconfig` stay shared read-only — no single-use tokens there.
  `claude_local` is wired to nothing today (AGENTS.md), so this costs no
  coverage.

Invariant 1 is the reason the relay port must differ: one canonical Buzz host
= one community, enforced by NIP-42/98 signature verification. If the
rehearsal's `BUZZ_RELAY_URL` equalled the live one its agents would join and
sign into the *real* community. The harness refuses to start in that case
rather than warning.

## 既有安裝: 啟用科學家 lane

乾淨機器**應該不需要這段** —— 設計上 `scripts/setup.sh` 一次到位, 而這件事目前是
**靜態稽核過的, 不是排練過的**: `tests/audit-bootstrap.sh` 逐條確認每一份科學家狀態
都有 compose one-shot 或 entrypoint 當非互動、冪等的產生者, 且沒有東西跟它搶 —— 但它
是對原始碼 grep, 不是真的跑一次。真正的證明在**這台之外**跑:
`tests/fresh-install.sh` (上一節) 把 repo clone 到另一個 compose project 再走一次
`setup.sh`, 因為就地 `docker compose down -v` 會毀掉現在這台的
community/board/memory/prototype/租約。所以: 稽核綠燈
**抓不到**「產生者存在但根本沒被呼叫」「跑了、exit 0、什麼都沒做」「產生的值是錯的」
「`patches/` 沒 `prepare.sh` 進 `upstream/`」以及「沒人寫成一條 row 的順序邊」。
這段是給目前那台**已經在跑**
的 stack 的一次性手動調整 (`AGENTS.md`「部署假設」: 不為單一機器建立升級路徑)。需要它
的原因只有一個: compose 的 one-shot 在容器已存在且 exit 0 時不會重跑 ——
`buzz-keys` / `buzz-bootstrap` / `tencentdb-bootstrap` / `paperclip-bootstrap` 這四個
既有的 one-shot 全部落在這一類。`devenv-expert-leases` 是這次新增的服務, 沒有既有容器
可比對, 第一次 `up` 就會自己跑, 不需要手動催。

```bash
# 1. .env 補一把 per-profile 金鑰 (16 字元以上; 少於 16 會 fail-closed 全部 401)
grep -q '^HERMES_SCIENTIST_API_KEY=' .env || \
  printf 'HERMES_SCIENTIST_API_KEY=%s\n' "$(head -c 24 /dev/urandom | base64 | tr -d '/+=' | head -c 32)" >> .env

# 2. 重建 image 並套用 compose 改動 (也會建立新服務 devenv-expert-leases)
#
#    ⚠ 這一步到 3a 之間 hermes 會 crash-loop, 大約 180 秒一輪 —— 是預期的, 不用管。
#    原因: hermes entrypoint 開頭的 `wait_for_keys /keys/paperclip-api.key
#    /keys/tencentdb-admin-user-id /keys/scientist.nsec`
#    (patches/hermes/hermes-entrypoint.sh:45) 等不到就 `return 1`, 而 entrypoint 跑在
#    `set -eu` 下且這個呼叫沒有 `|| true`, 所以整個 entrypoint 直接結束、容器重啟。
#    此時 scientist.nsec 還不存在 (3a 才會產生它), 於是它等滿 180s → 印 WARNING →
#    退出 → 再等 180s。3a 一落地, 下一輪就會過。日誌看起來很嚇人但沒有壞任何東西;
#    真的想避開就把這一步的 hermes 留到 3a 之後再 `docker compose up -d hermes`。
scripts/prepare.sh && docker compose up -d --build

# 3a. 科學家鑰匙先重跑。buzz-bootstrap 在 compose 裡只 depends_on buzz (已經
#     healthy), 不 depends_on buzz-keys 本身 —— 那條邊在新機器上是靠 buzz
#     間接 depends_on buzz-keys 撐出來的, 對「已經在跑」的 buzz 不成立。跟
#     下一步驟的三個 one-shot 一起下在同一條指令會讓 buzz-bootstrap 有機會
#     搶先讀到還不存在的 scientist.pub —— add-member.sh 讀不到就默默
#     skip, 不是失敗, 所以看起來像成功但科學家其實沒被加進 relay membership。
docker compose up --force-recreate buzz-keys

# 3b. 其餘三個 one-shot 彼此獨立 (也不回頭依賴 3a 之外的東西), 可以一起下:
docker compose up --force-recreate buzz-bootstrap tencentdb-bootstrap paperclip-bootstrap

# 4. hermes 的 profile 骨架 (SOUL.md、experiment-queue cron、金鑰鏡像) 是開機時
#    跑一次的 entrypoint 步驟, 不是像 frontdoor 的 register loop 那樣每 30 秒
#    自己重試的常駐迴圈 —— 光靠它的 wait_for_keys 等窗口 (最多 180s) 賭得到
#    上面兩步驟的時間差, 不保證。直接讓它的 entrypoint 再跑一次:
docker compose restart hermes

# 5. 驗證
tests/connectivity.sh && tests/scientist.sh
```

`tests/scientist.sh` 的「is a relay member」那條紅掉、其餘全綠時, 先看 `.env` 的
`BUZZ_RELAY_URL`: 還停在 `ws://localhost:3000` 預設值的安裝**一定**會紅在這一條, 而
測試本身不會指出原因。科學家是從 `hermes` 容器簽進 Buzz 的, 那個容器不與 relay 共享
network namespace, `localhost` 在它裡面指向自己。見上面 Quickstart 的
「Known limit: `BUZZ_RELAY_URL`」—— 改成本機的 LAN/tailnet IP 後重建
`buzz` / `frontdoor` / `hermes` (relay 只認一個 canonical host, 見不變量 1)。

四個既有的 one-shot 都是冪等的, 重跑幾次都不會產生重複資料: `buzz-keys` 只補缺的鑰匙
(既有的 relay/agent 身分不動, 所以 community 與成員關係不受影響)、`buzz-bootstrap` 每次
都對同一批 pubkey 重新 `add-member` (已是成員時後端本身冪等)、`tencentdb-bootstrap` 先
get 再 create、`paperclip-bootstrap` 是 reconcile 而非 create-only。

## 既有安裝: 科學家的 run timeout (600s → 1800s)

乾淨機器不需要這段 (`paperclip-bootstrap` 會直接寫對的值)。這台已經在跑的 stack 要一次
性套用, 因為 one-shot 在容器已存在且 exit 0 時不會重跑。

改的是 Scientist 的 `adapterConfig.timeoutSec`。hermes_gateway adapter 的預設是 **600s**
(`gateway/shared/constants.ts` 的 `DEFAULT_TIMEOUT_SEC`), 對這條 lane 太短: 第一張真正
派給科學家的研究票 (OPC-11, pgvector HNSW benchmark) 在 **601.7 秒**被砍 —— 砍在
`tool.started` 中間, log 裡唯一的痕跡是 `[hermes-gateway] stop requested for run …`。它
靠 `sessionKeyStrategy: "agent"` 在下一次喚醒接回去做完了, 但那筆 `timed_out` run 是真
成本 (整份 context 重讀一次, 而 issue 會停在 in_progress 直到有人再叫醒它)。

這是**牆鐘**上限, 不是 idle timeout —— 被砍的時候它正在連續工作。

```bash
scripts/prepare.sh && docker compose build paperclip
docker compose up --force-recreate --no-deps paperclip-bootstrap
```

預期輸出 `agent Scientist: adapterConfig reconciled`; 再跑一次會變成 `(config current)`
—— 那就是冪等性的證明 (它每次 PATCH 都會鑄一把新的 managed secret, 所以「第二次要安靜」
不是美觀問題)。**不需要重啟 paperclip**: `getAgent` 每次 run 都直接讀 DB, 沒有 cache。

驗證 (下一次科學家 run 的 log 開頭):

```bash
docker compose exec -T paperclip sh -c \
  'curl -fsS -H "Authorization: Bearer $(cat /paperclip/.opc/board-api.key)" \
   http://127.0.0.1:3100/api/companies/$(curl -fsS -H "Authorization: Bearer $(cat /paperclip/.opc/board-api.key)" \
   http://127.0.0.1:3100/api/companies | jq -r ".[0].id")/agents' \
  | jq -r '.[] | select(.name=="Scientist") | .adapterConfig.timeoutSec'
# → 1800
```

要換值就在 `.env` 設 `HERMES_SCIENTIST_TIMEOUT_SEC` (compose 會轉發給 bootstrap; 非整數
會 fail 到預設並印 WARNING, `0` 是「完全不設上限」會印 NOTE), 然後重跑上面那條
`up --force-recreate paperclip-bootstrap`。**不要在 board 上改** —— `timeoutSec` 是
bootstrap 主張的 key, 下次開機會被蓋回去。

`tests/scientist.sh` 有一條 `Scientist run timeout is raised above the adapter's 600s
default` 守著它。它刻意**不比對 1800** (那個數字已經在 compose 與 bootstrap 兩處, 第三
份就是漂移風險), 只主張「有設且 > 600」—— 所以刻意調成別的值不會讓 gate 紅, 但 key 掉了
或被降回預設會。
