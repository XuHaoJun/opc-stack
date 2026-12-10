#!/usr/bin/env bash
# Migration gate — runs against a LIVE stack, after an upgrade.
#   tests/migrations.sh [buzz|hermes|paperclip|tencentdb|all]
#
# This gate exists because every silent upgrade failure this stack has hit left
# it HEALTHY. The config ladder ate the front door's system_prompt and the
# container stayed green for 27 hours. A frozen schema overlay would revert an
# upstream module and leave 53 of 54 routes working. `tests/connectivity.sh` is
# green in both. So none of the probes below ask "is it up" — they ask "did the
# migration actually happen, and is what we own still there".
#
# Exit 0 = every assertion held. Exit 1 = at least one did not.
set -uo pipefail
cd "$(dirname "$0")/.."

if [ ! -f .env ]; then echo "FAIL  no .env — run scripts/setup.sh first"; exit 1; fi
. "$(dirname "$0")/../scripts/load-env.sh"; opc_load_env ./.env

TARGET="${1:-all}"
PASS=0; FAIL=0
pass() { echo "PASS  $1"; PASS=$((PASS+1)); }
fail() { echo "FAIL  $1"; FAIL=$((FAIL+1)); }
note() { echo "      $1"; }
section() { printf '\n── %s ──\n' "$1"; }

# `docker compose exec -T` so this works from a script; every command below is
# read-only.
dexec() { docker compose exec -T "$@" 2>/dev/null; }

# log_has <service> <extended-regex> — true when the service log matches.
#
# NOT `docker compose logs <svc> | grep -q`. grep -q exits on the first match,
# `docker compose logs` then dies of SIGPIPE, and `set -o pipefail` reports the
# whole pipeline as failed — so a matching log reads as "no match". On buzz
# (53k log lines) that turned a real "Database migrations complete" into a FAIL,
# and on the two probes below, where a match means TROUBLE, it would have turned
# a real failure into a silent PASS. grep -c consumes all input, so no SIGPIPE.
log_has() {
  local n
  n="$(docker compose logs "$1" 2>/dev/null | grep -cE "$2" || true)"
  [ "${n:-0}" != 0 ]
}

# ── buzz ────────────────────────────────────────────────────────────────
# sqlx embeds the migration set into the relay binary at compile time and
# validates it against _sqlx_migrations on every boot, so "applied count" and
# "files at the pin" must agree exactly. They disagree in two directions and
# both matter: fewer applied = the new migrations did not run; more applied =
# the running binary is OLDER than the volume (a downgrade), which sqlx would
# normally hard-fail on — if we can see it here, something bypassed that.
gate_buzz() {
  section "buzz"
  local files applied allok
  files="$(ls upstream/buzz/migrations/*.sql 2>/dev/null | wc -l | tr -d ' ')"
  applied="$(dexec buzz-db psql -U buzz -d buzz -Atc \
    'select count(*) from _sqlx_migrations;' | tr -d ' \r')"
  allok="$(dexec buzz-db psql -U buzz -d buzz -Atc \
    'select coalesce(bool_and(success), false) from _sqlx_migrations;' | tr -d ' \r')"
  if [ -z "$applied" ]; then
    fail "buzz: cannot read _sqlx_migrations (is buzz-db up?)"
    return
  fi
  if [ "$applied" = "$files" ]; then
    pass "buzz migrations applied: $applied/$files"
  else
    fail "buzz migrations applied: $applied but the pin ships $files"
    note "fewer = migrations did not run; more = the binary is older than the volume"
  fi
  [ "$allok" = t ] && pass "buzz no dirty migration" || \
    fail "buzz has a failed/dirty migration row — repair _sqlx_migrations by hand"
  if log_has buzz 'Database migrations complete'; then
    pass "buzz logged 'Database migrations complete'"
  else
    fail "buzz never logged 'Database migrations complete' — BUZZ_AUTO_MIGRATE may be off"
  fi
}

# ── paperclip ───────────────────────────────────────────────────────────
# Drizzle has no down migrations, and pending is computed as
# available − applied. A DOWNGRADE therefore reports "upToDate" and the old
# server runs happily against the new schema — silently. Counting both sides is
# the only way to see it.
gate_paperclip() {
  section "paperclip"
  local files applied psqlbin
  files="$(ls upstream/paperclip/packages/db/src/migrations/*.sql 2>/dev/null | wc -l | tr -d ' ')"
  # The embedded cluster's credentials are upstream defaults
  # (packages/db/src/migration-runtime.ts) for a loopback-only DB inside the
  # container; PAPERCLIP_DB_* overrides them if it is ever configured.
  applied="$(docker compose exec -T \
      -e PGPASSWORD="${PAPERCLIP_DB_PASSWORD:-paperclip}" paperclip sh -lc '
    b=$(ls -d /nix-seed/store/*postgresql-*/bin 2>/dev/null | head -1)
    [ -n "$b" ] || b=$(dirname "$(command -v psql 2>/dev/null)" 2>/dev/null)
    "$b/psql" -h 127.0.0.1 -p '"${PAPERCLIP_DB_PORT:-54329}"' \
      -U '"${PAPERCLIP_DB_USER:-paperclip}"' -d '"${PAPERCLIP_DB_NAME:-paperclip}"' \
      -Atc "select count(*) from drizzle.__drizzle_migrations;"' 2>/dev/null | tr -d ' \r')"
  if [ -z "$applied" ]; then
    fail "paperclip: cannot read drizzle.__drizzle_migrations (is the embedded cluster up?)"
    return
  fi
  if [ "$applied" = "$files" ]; then
    pass "paperclip migrations applied: $applied/$files"
  elif [ "$applied" -gt "$files" ] 2>/dev/null; then
    fail "paperclip has MORE applied ($applied) than the pin ships ($files) — this is a downgrade"
    note "drizzle reports upToDate in this state; old code is running against a newer schema"
  else
    fail "paperclip migrations applied: $applied but the pin ships $files"
  fi
  if log_has paperclip 'Refusing to start against a stale schema'; then
    fail "paperclip refused to start against a stale schema — read its log"
  else
    pass "paperclip no stale-schema refusal in log"
  fi
}

# ── hermes ──────────────────────────────────────────────────────────────
# Five separate things go wrong here and none of them surface at runtime:
#   1. our seeded _config_version drifting below upstream's default, so every
#      clean install silently runs an unreviewed ladder over our own template;
#   2. a config.yaml stamped below the support floor (12), where hermes refuses
#      to migrate and says so only in a boot line nobody reads;
#   3. reconcile appending a SECOND `platforms:` block, whose symptom is a
#      profile starting zero secondary adapters — with a warning that mentions
#      only api_server;
#   4. a home left at the previous config / state.db schema (the one-way
#      upgrade did not happen there);
#   5. managed scope not in effect (kanban, lazy installs, the Buzz platform).
gate_hermes() {
  section "hermes"
  local upstream_ver literal
  upstream_ver="$(sed -n 's/.*"_config_version": *\([0-9]\+\).*/\1/p' \
    upstream/hermes/hermes_cli/config_defaults.py 2>/dev/null | head -1)"
  literal="$(sed -n 's/^OPC_CONFIG_VERSION=\([0-9]\+\).*/\1/p' \
    patches/hermes/hermes-entrypoint.sh 2>/dev/null | head -1)"
  if [ -n "$upstream_ver" ] && [ "$literal" = "$upstream_ver" ]; then
    pass "hermes seeded _config_version matches upstream default ($literal)"
  else
    fail "hermes seeded _config_version is ${literal:-?}, upstream default is ${upstream_ver:-?}"
    note "clean installs would run _migrate_to_$((literal + 1))..$upstream_ver unattended over our template"
  fi

  local svc home
  for pair in "hermes:/opt/data" "hermes-dashboard:/opt/data" "frontdoor:/opt/data"; do
    svc="${pair%%:*}"; home="${pair##*:}"
    [ -n "$(docker compose ps -q "$svc" 2>/dev/null)" ] || continue
    local bad
    bad="$(dexec "$svc" sh -lc '
      for f in '"$home"'/config.yaml '"$home"'/profiles/*/config.yaml; do
        [ -f "$f" ] || continue
        v=$(sed -n "s/^_config_version: *//p" "$f" | head -1)
        p=$(grep -c "^platforms:" "$f")
        [ -n "$v" ] || echo "$f no-version"
        [ -n "$v" ] && [ "$v" -lt 12 ] 2>/dev/null && echo "$f below-floor:$v"
        [ "$p" -gt 1 ] && echo "$f duplicate-platforms:$p"
      done' )"
    if [ -z "$bad" ]; then
      pass "$svc config.yaml files: versioned at/above the floor, no duplicate platforms block"
    else
      fail "$svc config.yaml problems:"
      printf '%s\n' "$bad" | sed 's/^/      /'
    fi
  done

  # ── 4. the one-way upgrade actually happened, in every home ────────────
  # A home that still carries the previous schema is what an upgrade looks
  # like when a migration silently did not run: the containers are green, and
  # the next downgrade/restore decision is made on a wrong belief. So every
  # home's config.yaml must sit at upstream's DEFAULT_CONFIG _config_version and
  # every existing state.db at upstream's SCHEMA_VERSION, both read from the
  # RUNNING image (not from upstream/ on the host), as uid 10000, with sqlite
  # opened read-only (`mode=ro`): the gate writes nothing.
  #
  # upgrade.sh runs this right after `up --force-recreate`, while the homes are
  # still being migrated, by the processes that own them:
  #   - hermes /opt/data/config.yaml: stage2-hook (docker_config_migrate.py)
  #   - hermes profiles/*/config.yaml: hermes-entrypoint.sh (same script,
  #     HERMES_HOME=<profile>; upstream never migrates an existing profile)
  #   - frontdoor /opt/data/config.yaml: hermes-dashboard's stage2-hook (it
  #     runs the hermes image on the frontdoor home; the frontdoor seeds only)
  #   - every state.db: the first process that opens it (the gateway at start;
  #     the dashboard for the frontdoor home)
  # so the probe is polled until it holds, bounded by OPC_MIGRATION_WAIT_S
  # (default 300 s). A state.db that does not exist yet (a profile nobody has
  # talked to on a fresh install) is reported, not failed.
  local probe
  probe="$(cat <<'PY'
import glob, os, re, sqlite3, sys
from hermes_cli.config_defaults import DEFAULT_CONFIG
from persistence.sqlite._schema_ddl import SCHEMA_VERSION
want_cfg = int(DEFAULT_CONFIG["_config_version"])
bad = 0
for home in sys.argv[1:]:
    for h in sorted(glob.glob(home)):
        if not os.path.isfile(os.path.join(h, "config.yaml")):
            continue
        text = open(os.path.join(h, "config.yaml"), encoding="utf-8").read()
        m = re.search(r"^_config_version:[ \t]*([0-9]+)", text, re.M)
        cfg = int(m.group(1)) if m else None
        db_path = os.path.join(h, "state.db")
        if os.path.isfile(db_path):
            try:
                con = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=5)
                try:
                    row = con.execute("SELECT version FROM schema_version LIMIT 1").fetchone()
                finally:
                    con.close()
                db = int(row[0]) if row else None
            except sqlite3.Error as exc:
                db = f"unreadable ({exc})"
        else:
            db = "absent"
        ok = cfg == want_cfg and db in ("absent", SCHEMA_VERSION)
        bad += not ok
        print(f"{'ok ' if ok else 'BAD'} {h}: _config_version={cfg} (want {want_cfg}), "
              f"state.db schema_version={db} (want {SCHEMA_VERSION})")
sys.exit(1 if bad else 0)
PY
)"
  # check_homes_migrated <service> <python> <home glob>...
  check_homes_migrated() {
    local svc="$1" py="$2" out rc deadline
    shift 2
    if [ -z "$(docker compose ps -q "$svc" 2>/dev/null)" ]; then
      fail "$svc is not running: cannot check that its homes migrated"
      return
    fi
    deadline=$(( $(date +%s) + ${OPC_MIGRATION_WAIT_S:-300} ))
    while :; do
      out="$(docker compose exec -T -u 10000 -e HERMES_HOME=/opt/data "$svc" "$py" -c "$probe" "$@" 2>&1)"
      rc=$?
      [ "$rc" = 0 ] && break
      [ "$(date +%s)" -ge "$deadline" ] && break
      sleep 5
    done
    if [ "$rc" = 0 ]; then
      pass "$svc homes at upstream's config/state.db schema"
    else
      fail "$svc homes did not reach upstream's config/state.db schema within ${OPC_MIGRATION_WAIT_S:-300}s:"
    fi
    printf '%s\n' "$out" | sed 's/^/      /'
  }
  check_homes_migrated hermes /opt/hermes/.venv/bin/python '/opt/data' '/opt/data/profiles/*'
  check_homes_migrated frontdoor /opt/hermes-src/.venv/bin/python '/opt/data'

  # ── 5. managed scope is in effect, in both images ──────────────────────
  # Since v1.0.0 kanban-off, lazy-installs-off and buzz-platform-off are
  # managed scope (/etc/hermes/config.yaml, baked from
  # patches/{hermes,buzz}/managed-config.yaml), not seeded lines: save_config
  # strips managed leaves from the home's file, so check the EFFECTIVE config.
  local managed
  managed="$(cat <<'PY'
from hermes_cli.config import load_config
c = load_config()
problems = []
if "kanban" not in (c.get("agent", {}).get("disabled_toolsets") or []):
    problems.append(f"agent.disabled_toolsets={c.get('agent', {}).get('disabled_toolsets')!r}")
if c.get("kanban", {}).get("dispatch_in_gateway") is not False:
    problems.append(f"kanban.dispatch_in_gateway={c.get('kanban', {}).get('dispatch_in_gateway')!r}")
if c.get("security", {}).get("allow_lazy_installs") is not False:
    problems.append(f"security.allow_lazy_installs={c.get('security', {}).get('allow_lazy_installs')!r}")
buzz = (c.get("platforms", {}) or {}).get("buzz", {}) or {}
if buzz.get("enabled") is not False:
    problems.append(f"platforms.buzz.enabled={buzz.get('enabled')!r}")
if problems:
    raise SystemExit("effective config: " + "; ".join(problems))
PY
)"
  local svc_py out
  for svc_py in hermes:/opt/hermes/.venv/bin/python frontdoor:/opt/hermes-src/.venv/bin/python; do
    svc="${svc_py%%:*}"
    if out="$(docker compose exec -T -u 10000 -e HERMES_HOME=/opt/data "$svc" "${svc_py#*:}" -c "$managed" 2>&1)"; then
      pass "$svc effective config: kanban off, lazy installs off, Buzz platform off (managed scope)"
    else
      fail "$svc effective config breaks managed scope — invariant 2 (check /etc/hermes/config.yaml):"
      printf '%s\n' "$out" | tail -5 | sed 's/^/      /'
    fi
  done

  # The two things we own in those files, that a migration or a dashboard edit
  # can remove without any runtime symptom.
  #
  # Both are SEEDED during boot (the frontdoor restores its conversational
  # system_prompt after the ACP runtime is up, ~a minute in), so a gate that runs
  # while a stack is still starting must wait for the seed rather than read the
  # file mid-boot and report the 2026-08-17 failure on a healthy install.
  wait_for_config_grep() { # <service> <pattern> [timeout-seconds]
    local deadline=$(( $(date +%s) + ${3:-120} ))
    while [ "$(date +%s)" -lt "$deadline" ]; do
      dexec "$1" sh -lc "grep -q '$2' /opt/data/config.yaml" && return 0
      sleep 3
    done
    return 1
  }
  if wait_for_config_grep frontdoor system_prompt; then
    pass "frontdoor system_prompt present"
  else
    fail "frontdoor config.yaml has no system_prompt — this is the 2026-08-17 failure exactly"
  fi
  if dexec hermes sh -lc 'test -f /opt/hermes/SOUL.md && test -s /opt/data/SOUL.md'; then
    pass "hermes SOUL.md present in the agent home"
  else
    fail "hermes SOUL.md missing from the agent home — the delegation rule is not in effect"
  fi
}

# ── tencentdb ───────────────────────────────────────────────────────────
# No version stamp exists anywhere (user_version = 0 on all three sqlite
# files), migrations are detected by probing for columns, and a failed one sets
# degraded = true and turns every write into a no-op. So the probes are: did it
# degrade, do the FTS marker columns exist, and does every route the running
# tag declares actually answer.
gate_tencentdb() {
  section "tencentdb"
  if log_has tencentdb-core '[Dd]egraded|Store init failed|refusing to proceed without functional store'; then
    fail "tencentdb-core logged a degraded/failed store — writes are silently no-ops"
    docker compose logs tencentdb-core 2>/dev/null | \
      grep -iE 'degraded|Store init failed' | tail -3 | sed 's/^/      /'
  else
    pass "tencentdb-core store not degraded"
  fi

  # FTS5 cannot ALTER ADD COLUMN, so upstream drops and rebuilds the index when
  # a marker column is missing. Absent markers = the rebuild did not happen.
  local cols missing=""
  # No sqlite3 CLI in that image and better-sqlite3 is not resolvable from the
  # container root; node 22's built-in node:sqlite reads the file directly.
  cols="$(dexec tencentdb-core node -e '
    const {DatabaseSync} = require("node:sqlite");
    const db = new DatabaseSync("/data/tdai-memory/vectors.db", {readOnly: true});
    console.log(db.prepare("pragma table_info(l1_fts)").all().map(r => r.name).join(" "));
  ' 2>/dev/null)"
  if [ -z "$cols" ]; then
    fail "tencentdb: cannot read l1_fts schema from vectors.db"
  else
    for c in content_original task_id user_id agent_id version; do
      case " $cols " in *" $c "*) ;; *) missing="$missing $c";; esac
    done
    if [ -z "$missing" ]; then
      pass "tencentdb l1_fts carries the v5 marker columns"
    else
      fail "tencentdb l1_fts is missing marker column(s):$missing — the FTS rebuild did not run"
    fi
  fi

  # The route sweep. An empty body against a route whose zod schema exists is a
  # 400; against a route whose schema module lost the export it is a 500,
  # because bind() derefs the schema lazily inside the handler. This is the
  # assertion that catches a build-time overlay reverting upstream's additions
  # — the failure that otherwise shows up as 53 of 54 routes working.
  local router port key routes total=0 bad=0
  router=upstream/tencentdb-agent-memory/MemoryCore/src/metadata/router/v3-meta-router.ts
  port="${TENCENTDB_CORE_PORT:-8420}"
  key="${TENCENTDB_GATEWAY_API_KEY:-}"
  if [ ! -f "$router" ]; then
    fail "tencentdb: cannot find $router to enumerate routes"
    return
  fi
  routes="$(grep -oE '\$\{V3_PREFIX\}/[a-z0-9/_-]+' "$router" | sed 's|${V3_PREFIX}|/v3/meta|' | sort -u)"
  for r in $routes; do
    total=$((total + 1))
    local code
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 -X POST \
      "http://127.0.0.1:$port$r" -H 'content-type: application/json' \
      -H "authorization: Bearer $key" -d '{}' 2>/dev/null || echo 000)"
    case "$code" in
      5*|000) echo "      5xx  $r -> $code"; bad=$((bad + 1)) ;;
    esac
  done
  if [ "$bad" = 0 ]; then
    pass "tencentdb meta routes answer: $total/$total non-5xx"
  else
    fail "tencentdb $bad of $total meta routes returned 5xx on an empty body"
    note "a 500 here means the route's zod schema is undefined — the schema module lost an export"
  fi

  # The proxy regenerates its config every boot; a stale one means the
  # entrypoint did not run (or the reconcile was reverted).
  if dexec tencentdb-proxy sh -lc 'test -f /data/config.yaml'; then
    pass "tencentdb-proxy config.yaml present"
  else
    fail "tencentdb-proxy has no /data/config.yaml"
  fi
}

case "$TARGET" in
  buzz)      gate_buzz ;;
  paperclip) gate_paperclip ;;
  hermes)    gate_hermes ;;
  tencentdb) gate_tencentdb ;;
  all)       gate_buzz; gate_paperclip; gate_hermes; gate_tencentdb ;;
  *)         echo "usage: tests/migrations.sh [buzz|hermes|paperclip|tencentdb|all]" >&2; exit 1 ;;
esac

printf '\n── %d passed, %d failed ──\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
