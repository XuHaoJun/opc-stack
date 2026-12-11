#!/bin/sh
# Exercise scripts/upgrade-preflight.sh against real git fixture repos.
#
# Offline: the fixtures are actual git repos built in a temp dir, with no
# `origin` remote, so the script's `git fetch` fails and it falls back to the
# local object store — a path worth covering anyway. Nothing touches the real
# checkout, images, containers or volumes.
#
# Each case pins one behaviour that has to hold for the upgrade path to be
# trustworthy: a clean bump must be silent, and each class of trouble must be
# LOUD rather than merely mentioned in a document.
set -eu
cd "$(dirname "$0")/.."

REPO_ROOT="$PWD"
fx="$(mktemp -d)"
trap 'rm -rf "$fx"' EXIT

fail() { echo "FAIL  $1" >&2; exit 1; }

# run <component> <tag> → stdout in $OUT, exit code in $RC
run() {
    set +e
    OUT="$(cd "$fx" && ./scripts/upgrade-preflight.sh "$1" "$2" 2>&1)"
    RC=$?
    set -e
}
expect_rc() {
    [ "$RC" = "$1" ] || fail "$2: expected exit $1, got $RC
$OUT"
}
expect_out() {
    printf '%s' "$OUT" | grep -qF "$1" || fail "$2: missing from report: $1
$OUT"
}
expect_no_out() {
    printf '%s' "$OUT" | grep -qF "$1" && fail "$2: should not have reported: $1
$OUT"
    return 0
}

git_init() { # git_init <dir>
    mkdir -p "$1"
    git -C "$1" init -q
    git -C "$1" config user.email t@t; git -C "$1" config user.name t
}
git_tag() { # git_tag <dir> <tag>
    git -C "$1" add -A
    git -C "$1" commit -qm "$2"
    git -C "$1" tag "$2"
}

mkdir -p "$fx/scripts" "$fx/patches/hermes" "$fx/patches/buzz"
cp "$REPO_ROOT/scripts/upgrade-preflight.sh" "$fx/scripts/upgrade-preflight.sh"
cp "$REPO_ROOT/scripts/tag-family.sh" "$fx/scripts/tag-family.sh"
chmod +x "$fx/scripts/upgrade-preflight.sh"

# ── unusable inputs report exit 2, never a verdict ──────────────────────
run nosuch v1.0.0
expect_rc 2 "unknown component"
mkdir -p "$fx/upstream"
run buzz v1.0.0
expect_rc 2 "missing submodule"

# ── buzz: additions-only is clean; an edited migration is a hard finding ──
b="$fx/upstream/buzz"
git_init "$b"
mkdir -p "$b/migrations"
printf 'CREATE TABLE a();\n' > "$b/migrations/0001_a.sql"
printf 'FROM scratch\n' > "$b/Dockerfile"
# Every path the preflight's PATCH_INPUTS table names for buzz: a fixture that
# omits one produces a "build input GONE" finding, which is the check working.
for f in Cargo.toml package.json pnpm-lock.yaml pnpm-workspace.yaml; do
    printf 'x\n' > "$b/$f"
done
for d in crates web admin-web patches; do
    mkdir -p "$b/$d"; printf 'x\n' > "$b/$d/keep"
done
# The memory-ingress overlay (patches/buzz/patches/opc-memory-ingress-meta.patch) is
# dry-run against the NEW tag and its three buzz-acp anchors are checked, so the
# fixture carries both halves — same shape as the tencentdb overlay case below. A
# fixture without them makes every buzz case report "anchor GONE", which is the check
# working on a repo that simply is not buzz.
mkdir -p "$b/crates/buzz-acp/src"
cat > "$b/crates/buzz-acp/src/queue.rs" <<'EOF'
pub fn format_prompt(batch: &FlushBatch) -> Vec<String> {
    let mut blocks = Vec::new();
    blocks.push(render_events(batch));
    blocks
}
EOF
printf 'fn session_prompt_blocks_with_idle_timeout() {}\n' > "$b/crates/buzz-acp/src/pool.rs"
printf 'fn build_prompt_params() {}\n' > "$b/crates/buzz-acp/src/acp.rs"
# The builder stage applies three more overlays after the memory-ingress one
# (event tag CLI, event gate, self-delete tombstone). Each is probed in that order.
mkdir -p "$b/crates/buzz-cli/src/commands" "$b/crates/buzz-relay/src/handlers"
printf 'pub fn send_message(args: Args) {\n    post(args)\n}\n' > "$b/crates/buzz-cli/src/commands/messages.rs"
printf 'pub mod commands;\n' > "$b/crates/buzz-cli/src/lib.rs"
printf 'pub fn gate(event: &Event) -> bool {\n    true\n}\n' > "$b/crates/buzz-acp/src/lib.rs"
printf 'pub fn on_delete(event: &Event) {\n    remove(event)\n}\n' > "$b/crates/buzz-relay/src/handlers/side_effects.rs"
# ── Silo/mc pins: opc's own copies (compose + paperclip Dockerfile) and the four
# upstream copies at the fixture tags. The preflight reads the TARGET tag with
# `git show`, so these are plain text, not a parsed compose file.
H64a=$(printf 'a%.0s' $(seq 1 64)); H64b=$(printf 'b%.0s' $(seq 1 64))
H64c=$(printf 'c%.0s' $(seq 1 64)); H64d=$(printf 'd%.0s' $(seq 1 64))
SILO_OLD="pgsty/silo:RELEASE.2026-09-16T00-00-00Z@sha256:$H64a"
MC_OLD="pgsty/mc:RELEASE.2026-09-16T00-00-00Z@sha256:$H64b"
SILO_NEW="pgsty/silo:RELEASE.2026-11-12T00-00-00Z@sha256:$H64c"
MC_NEW="pgsty/mc:RELEASE.2026-11-12T00-00-00Z@sha256:$H64d"
cat > "$fx/docker-compose.yml" <<EOF
services:
  buzz-minio:
    image: $SILO_OLD
  buzz-minio-init:
    image: $MC_OLD
  devenv-s3:
    image: $SILO_OLD
EOF
mkdir -p "$fx/patches/paperclip"
printf 'FROM %s AS minio-client\n' "$MC_OLD" > "$fx/patches/paperclip/Dockerfile"
# write_upstream_pins <dir> <silo> <mc>: the four canonical copies, same pins.
write_upstream_pins() {
    mkdir -p "$1/deploy/compose" "$1/deploy/charts/buzz"
    printf '    image: %s\n    image: %s\n' "$2" "$3" > "$1/deploy/compose/compose.yml"
    printf '    image: %s\n    image: %s\n' "$2" "$3" > "$1/docker-compose.yml"
    printf '    image: %s\n    image: %s\n' "$2" "$3" > "$1/docker-compose.harness.yml"
    printf 'minio:\n  image: %s\n  mcImage: %s\n' "$2" "$3" > "$1/deploy/charts/buzz/values.yaml"
}
write_upstream_pins "$b" "$SILO_OLD" "$MC_OLD"

git_tag "$b" v1.0.0
printf 'CREATE TABLE b();\n' > "$b/migrations/0002_b.sql"
git_tag "$b" v1.1.0
mkdir -p "$fx/patches/buzz/patches"
cat > "$fx/patches/buzz/patches/opc-memory-ingress-meta.patch" <<'EOF'
--- a/crates/buzz-acp/src/queue.rs
+++ b/crates/buzz-acp/src/queue.rs
@@ -1,5 +1,6 @@
 pub fn format_prompt(batch: &FlushBatch) -> Vec<String> {
     let mut blocks = Vec::new();
+    blocks.push(memory_events_meta(batch));
     blocks.push(render_events(batch));
     blocks
 }
EOF
cat > "$fx/patches/buzz/patches/opc-event-tag-cli.patch" <<'EOF'
--- a/crates/buzz-cli/src/commands/messages.rs
+++ b/crates/buzz-cli/src/commands/messages.rs
@@ -1,3 +1,4 @@
 pub fn send_message(args: Args) {
+    let args = with_opc_event_tag(args);
     post(args)
 }
--- a/crates/buzz-cli/src/lib.rs
+++ b/crates/buzz-cli/src/lib.rs
@@ -1 +1,2 @@
 pub mod commands;
+pub mod opc_event;
EOF
cat > "$fx/patches/buzz/patches/opc-event-gate.patch" <<'EOF'
--- a/crates/buzz-acp/src/lib.rs
+++ b/crates/buzz-acp/src/lib.rs
@@ -1,3 +1,4 @@
 pub fn gate(event: &Event) -> bool {
+    if opc_event_seen(event) { return false; }
     true
 }
EOF
cat > "$fx/patches/buzz/patches/opc-self-delete-tombstone.patch" <<'EOF'
--- a/crates/buzz-relay/src/handlers/side_effects.rs
+++ b/crates/buzz-relay/src/handlers/side_effects.rs
@@ -1,3 +1,4 @@
 pub fn on_delete(event: &Event) {
+    tombstone_self_delete(event);
     remove(event)
 }
EOF

git -C "$b" checkout -q v1.0.0
run buzz v1.1.0
expect_rc 0 "buzz additions-only"
expect_out "migrations added: 1" "buzz additions-only"
expect_out "event tag CLI patch applies cleanly at v1.1.0" "buzz additions-only"
expect_out "event gate patch applies cleanly at v1.1.0" "buzz additions-only"
expect_out "self-delete tombstone patch applies cleanly at v1.1.0" "buzz additions-only"

git -C "$b" checkout -q master 2>/dev/null || git -C "$b" checkout -q main
printf 'CREATE TABLE a2();\n' > "$b/migrations/0001_a.sql"
git_tag "$b" v1.2.0
git -C "$b" checkout -q v1.0.0
run buzz v1.2.0
expect_rc 1 "buzz edited migration"
expect_out "were MODIFIED" "buzz edited migration"

# A renamed buzz-acp anchor breaks the overlay, and the build only finds out during
# `docker compose build` — the preflight has to say so first.
git -C "$b" checkout -q master 2>/dev/null || git -C "$b" checkout -q main
git -C "$b" checkout -q v1.0.0 -- migrations/0001_a.sql
sed -i 's/pub fn format_prompt(/pub fn render_prompt(/' "$b/crates/buzz-acp/src/queue.rs"
git_tag "$b" v1.3.0
git -C "$b" checkout -q v1.0.0
run buzz v1.3.0
expect_rc 1 "buzz-acp anchor renamed"
expect_out "anchor GONE at v1.3.0: pub fn format_prompt(" "buzz-acp anchor renamed"
expect_out "does NOT apply" "buzz-acp anchor renamed"

# The later builder overlays were never probed: drift there surfaced only as a
# failed `docker compose build`. Each one breaking alone is named alone.
git -C "$b" checkout -q master 2>/dev/null || git -C "$b" checkout -q main
git -C "$b" checkout -q v1.0.0 -- crates/buzz-acp/src/queue.rs
sed -i 's/    remove(event)/    purge(event)/' "$b/crates/buzz-relay/src/handlers/side_effects.rs"
git_tag "$b" v1.4.0
git -C "$b" checkout -q v1.0.0
run buzz v1.4.0
expect_rc 1 "buzz tombstone patch context moved"
expect_out "self-delete tombstone patch does NOT apply at v1.4.0" "buzz tombstone patch context moved"
expect_out "event gate patch applies cleanly at v1.4.0" "buzz tombstone patch context moved"
expect_out "memory-ingress metadata patch applies cleanly at v1.4.0" "buzz tombstone patch context moved"

# Same pins at v1.1.0 (the earlier additions-only case): silent on Silo/mc.
git -C "$b" checkout -q v1.0.0
run buzz v1.1.0
expect_rc 0 "buzz same Silo/mc pins"
expect_no_out "Silo/mc pin drift" "buzz same Silo/mc pins"
expect_no_out "Buzz upstream left Silo" "buzz same Silo/mc pins"

# Upstream bumped both pins: a finding with old pin, new pin and the steps.
git -C "$b" checkout -q -b silo-bump v1.0.0
write_upstream_pins "$b" "$SILO_NEW" "$MC_NEW"
git_tag "$b" v2.0.0
git -C "$b" checkout -q v1.0.0
run buzz v2.0.0
expect_rc 1 "buzz Silo/mc bumped"
expect_out "Silo/mc pin drift" "buzz Silo/mc bumped"
expect_out "RELEASE.2026-09-16T00-00-00Z" "buzz Silo/mc bumped"
expect_out "RELEASE.2026-11-12T00-00-00Z" "buzz Silo/mc bumped"
expect_out "buzz-miniodata" "buzz Silo/mc bumped"
expect_out "tests/s3-pins.sh --pull" "buzz Silo/mc bumped"
expect_out "20261112" "buzz Silo/mc bumped"
expect_no_out "Buzz upstream left Silo" "buzz Silo/mc bumped"

# opc already NEWER than upstream is allowed: no drift.
git -C "$b" checkout -q -b silo-older v1.0.0
write_upstream_pins "$b" "pgsty/silo:RELEASE.2026-01-01T00-00-00Z@sha256:$H64c" "$MC_OLD"
git_tag "$b" v2.1.0
git -C "$b" checkout -q v1.0.0
run buzz v2.1.0
expect_rc 0 "buzz opc newer than upstream"
expect_no_out "Silo/mc pin drift" "buzz opc newer than upstream"
expect_out "opc equal to or newer than Buzz upstream" "buzz opc newer than upstream"

# Upstream copies disagree with each other: separate finding.
git -C "$b" checkout -q -b silo-split v1.0.0
printf 'minio:\n  image: %s\n  mcImage: %s\n' "$SILO_NEW" "$MC_OLD" > "$b/deploy/charts/buzz/values.yaml"
git_tag "$b" v2.2.0
git -C "$b" checkout -q v1.0.0
run buzz v2.2.0
expect_rc 1 "buzz upstream copies disagree"
expect_out "upstream copies disagree" "buzz upstream copies disagree"

# A missing upstream copy is a finding, never a silent skip.
git -C "$b" checkout -q -b silo-missing v1.0.0
git -C "$b" rm -q docker-compose.harness.yml
git_tag "$b" v2.3.0
git -C "$b" checkout -q v1.0.0
run buzz v2.3.0
expect_rc 1 "buzz upstream copy missing"
expect_out "MISSING" "buzz upstream copy missing"
expect_out "docker-compose.harness.yml" "buzz upstream copy missing"

# Upstream moved to another image: say so; devenv stays on Silo.
git -C "$b" checkout -q -b silo-left v1.0.0
printf '    image: rustfs/rustfs:1.0.0\n    image: %s\n' "$MC_OLD" > "$b/deploy/compose/compose.yml"
git_tag "$b" v3.0.0
git -C "$b" checkout -q v1.0.0
run buzz v3.0.0
expect_rc 1 "buzz upstream left Silo"
expect_out "Buzz upstream left Silo" "buzz upstream left Silo"
expect_no_out "copies disagree" "buzz upstream left Silo"
expect_no_out "Silo/mc pin drift" "buzz upstream left Silo"

# I1: canonical still pins silo but lost its mc pin: not a silent skip.
git -C "$b" checkout -q -b mc-dropped v1.0.0
printf '    image: %s\n' "$SILO_OLD" > "$b/deploy/compose/compose.yml"
git_tag "$b" v3.1.0
git -C "$b" checkout -q v1.0.0
run buzz v3.1.0
expect_rc 1 "buzz canonical dropped mc pin"
expect_out "no longer pins pgsty/mc" "buzz canonical dropped mc pin"

# I2: an opc copy that is not fully pinned must not drop out silently.
cp "$fx/docker-compose.yml" "$fx/docker-compose.yml.keep"
sed -i "/devenv-s3:/{n;s|image: .*|image: pgsty/silo:latest|}" "$fx/docker-compose.yml"
run buzz v1.1.0
expect_rc 1 "opc silo copy without digest"
expect_out "opc Silo/mc pins incomplete" "opc silo copy without digest"
# I2: opc copies that differ among themselves (both newer than upstream).
cp "$fx/docker-compose.yml.keep" "$fx/docker-compose.yml"
sed -i "/devenv-s3:/{n;s|image: .*|image: pgsty/silo:RELEASE.2026-12-01T00-00-00Z@sha256:$H64d|}" "$fx/docker-compose.yml"
run buzz v1.1.0
expect_rc 1 "opc silo copies differ"
expect_out "opc Silo/mc pins disagree" "buzz opc silo copies differ"
cp "$fx/docker-compose.yml.keep" "$fx/docker-compose.yml"
# (b) a commented-out old pin is not a pin.
sed -i "1i # was $SILO_OLD" "$fx/docker-compose.yml"
sed -i "/devenv-s3:/{n;s|image: .*|image: pgsty/silo:latest|}" "$fx/docker-compose.yml"
run buzz v1.1.0
expect_out "opc Silo/mc pins incomplete" "buzz commented pin ignored"
cp "$fx/docker-compose.yml.keep" "$fx/docker-compose.yml"

# ── hermes: _config_version drift names the exact ladder steps ───────────
h="$fx/upstream/hermes"
git_init "$h"
mkdir -p "$h/hermes_cli" "$h/docker"
cat > "$h/hermes_cli/config_defaults.py" <<'EOF'
DEFAULT_CONFIG = {
    "_config_version": 40,
}
EOF
cat > "$h/hermes_cli/config_migrations.py" <<'EOF'
def _migrate_to_40(results, quiet): pass
def _migrate_to_41(results, quiet): pass
EOF
cat > "$h/hermes_cli/container_boot.py" <<'EOF'
def _read_container_argv(): pass
def _strip_container_argv_prefix(): pass
def _is_dashboard_container(): pass
EOF
printf 'FROM scratch\n' > "$h/Dockerfile"
printf 'x\n' > "$h/docker/stage2-hook.sh"
printf 'x\n' > "$h/docker/entrypoint-dispatch.sh"
for f in pyproject.toml uv.lock package.json; do printf 'x\n' > "$h/$f"; done
for d in web ui-tui apps/shared plugins scripts; do
    mkdir -p "$h/$d"; printf 'x\n' > "$h/$d/keep"
done
# The ACP sidecar patch (patches/buzz/patches/hermes-acp-memory-ingress.patch) is
# applied to a hermes checkout whose tag scripts/upgrade.sh realigns to this one, so
# the preflight dry-runs it here. Every path it archives has to exist at the tag.
mkdir -p "$h/acp_adapter" "$h/agent" "$h/gateway" "$h/tui_gateway/contracts"
cat > "$h/acp_adapter/content.py" <<'EOF'
def blocks_to_text(text_parts):
    return "\n".join(text_parts)
EOF
printf 'class GatewayACPAgent: pass\n' > "$h/acp_adapter/gateway_server.py"
# A large source catches early grep exits misreported as a missing anchor under pipefail.
for _i in $(seq 1 6000); do printf '# native gateway source padding\n' >> "$h/acp_adapter/gateway_server.py"; done
for f in acp_adapter/gateway_media.py agent/conversation_loop.py agent/memory_manager.py \
  agent/turn_facade.py run_agent.py gateway/session_cli_turn.py gateway/session_controls.py \
  gateway/session_authority.py gateway/run_turn_runner.py tui_gateway/contracts/canonical_sessions.py \
  hermes_cli/web_server.py hermes_cli/web_server_session_relay.py; do
    printf 'x\n' > "$h/$f"
done
mkdir -p "$fx/patches/buzz/patches"
cat > "$fx/patches/buzz/patches/hermes-acp-memory-ingress.patch" <<'EOF'
--- a/acp_adapter/content.py
+++ b/acp_adapter/content.py
@@ -1,2 +1,3 @@
 def blocks_to_text(text_parts):
+    # memory ingress: carry _meta alongside the joined text
     return "\n".join(text_parts)
EOF
# The gateway guards patch is dry-run the same way; its own anchor lives in
# gateway_runtime.py so the context-moved case below can break it alone.
printf 'def ensure_gateway_runtime(profile_home):\n    import time\n' > "$h/hermes_cli/gateway_runtime.py"
# The probe derives the files to archive from the patch itself. A hard-coded
# list once omitted hermes_cli/gateway.py, and the real v1.0.1 bump reported
# "does NOT apply" for a patch that applied cleanly: a false finding is how a
# gate trains people to ACK findings unread. The /dev/null section is a file the
# patch creates; it has no upstream counterpart to archive.
printf 'def gateway_command(args):\n    return run(args)\n' > "$h/hermes_cli/gateway.py"
cat > "$fx/patches/buzz/patches/hermes-opc-gateway-guards.patch" <<'EOF'
--- a/hermes_cli/gateway_runtime.py
+++ b/hermes_cli/gateway_runtime.py
@@ -1,2 +1,3 @@
 def ensure_gateway_runtime(profile_home):
+    from hermes_cli import opc_guards
     import time
--- a/hermes_cli/gateway.py
+++ b/hermes_cli/gateway.py
@@ -1,2 +1,3 @@
 def gateway_command(args):
+    # opc: attach-only
     return run(args)
--- /dev/null
+++ b/hermes_cli/opc_guards.py
@@ -0,0 +1 @@
+ATTACH_ONLY = True
EOF
# Upstream decision D3 (retire the standalone dashboard into the Webapp) left the
# public tracker #160209; its one public trace is the gate that sends Hermes
# Cloud dashboards to their Webapp. The probe watches that function.
mkdir -p "$h/hermes_cli/web_routers"
cat > "$h/hermes_cli/web_routers/status.py" <<'EOF'
def _hosted_webapp_move():
    if not stamped:
        return None
    return {"state": "ready"}


def _fts_rebuild_status():
    return None
EOF
git_tag "$h" v2026.1.1
# Upstream keeps prerelease aliases on the release commit, and `tag --points-at`
# lists them first alphabetically. The report must name the stable tag.
git -C "$h" tag rc.3-v2026.1.1
git -C "$h" tag waived-rc.3-v2026.1.1-1
printf 'OPC_CONFIG_VERSION=40\n' > "$fx/patches/hermes/hermes-entrypoint.sh"
run hermes v2026.1.1
expect_rc 0 "hermes aligned config version"
expect_out "seeded literal: 40" "hermes aligned config version"

sed -i 's/"_config_version": 40/"_config_version": 42/' "$h/hermes_cli/config_defaults.py"
cat >> "$h/hermes_cli/config_migrations.py" <<'EOF'
def _migrate_to_42(results, quiet): pass
EOF
git_tag "$h" v2026.2.2
git -C "$h" checkout -q v2026.1.1
run hermes v2026.2.2
expect_rc 1 "hermes config version drift"
expect_out "upgrade preflight: hermes v2026.1.1 → v2026.2.2" "hermes pin prefers the stable tag"
expect_no_out "rc.3-v2026.1.1" "hermes pin prefers the stable tag"
expect_out "_config_version drift" "hermes config version drift"
expect_out "_migrate_to_41" "hermes config version drift"
expect_out "_migrate_to_42" "hermes config version drift"
expect_no_out "_migrate_to_40" "hermes config version drift"

# A renamed private helper breaks tests/scientist.sh and the shell mirror in
# hermes-entrypoint.sh, with a symptom that looks like a lane regression.
git -C "$h" checkout -q master 2>/dev/null || git -C "$h" checkout -q main
sed -i 's/def _is_dashboard_container/def _is_dash_container/' "$h/hermes_cli/container_boot.py"
git_tag "$h" v2026.3.3
git -C "$h" checkout -q v2026.1.1
run hermes v2026.3.3
expect_rc 1 "hermes renamed argv helper"
expect_out "_is_dashboard_container is GONE" "hermes renamed argv helper"

# The sidecar patch's own hunk context moving is the same class of trouble, and it
# lands on the frontdoor build rather than on the hermes image.
git -C "$h" checkout -q master 2>/dev/null || git -C "$h" checkout -q main
git -C "$h" checkout -q v2026.1.1 -- hermes_cli/container_boot.py hermes_cli/config_defaults.py
sed -i 's/def blocks_to_text(text_parts):/def blocks_to_text(text_parts, sep):/' "$h/acp_adapter/content.py"
git_tag "$h" v2026.4.4
git -C "$h" checkout -q v2026.1.1
run hermes v2026.4.4
expect_rc 1 "hermes sidecar patch context moved"
expect_out "ACP sidecar patch does NOT apply" "hermes sidecar patch context moved"
expect_out "gateway guards patch applies cleanly" "hermes sidecar patch context moved"

# The guards patch is the same class of trouble, and lands on both image builds.
git -C "$h" checkout -q master 2>/dev/null || git -C "$h" checkout -q main
git -C "$h" checkout -q v2026.1.1 -- acp_adapter/content.py
sed -i 's/def ensure_gateway_runtime(profile_home):/def ensure_gateway_runtime(home):/' "$h/hermes_cli/gateway_runtime.py"
git_tag "$h" v2026.5.5
git -C "$h" checkout -q v2026.1.1
run hermes v2026.5.5
expect_rc 1 "hermes guards patch context moved"
expect_out "gateway guards patch does NOT apply at v2026.5.5" "hermes guards patch context moved"
expect_out "ACP sidecar patch applies cleanly" "hermes guards patch context moved"

# The builds apply the sidecar patch and THEN the guards patch to the same tree,
# so a guards hunk may legitimately sit on a line the sidecar patch added. Probing
# each patch against pristine upstream would call that a failure.
cp "$fx/patches/buzz/patches/hermes-opc-gateway-guards.patch" "$fx/guards.keep"
cat > "$fx/patches/buzz/patches/hermes-opc-gateway-guards.patch" <<'EOF'
--- a/acp_adapter/content.py
+++ b/acp_adapter/content.py
@@ -1,3 +1,4 @@
 def blocks_to_text(text_parts):
     # memory ingress: carry _meta alongside the joined text
+    # opc guard: attach-only
     return "\n".join(text_parts)
EOF
run hermes v2026.1.1
expect_rc 0 "hermes guards patch stacked on the sidecar patch"
expect_out "gateway guards patch applies cleanly" "hermes guards patch stacked on the sidecar patch"
cp "$fx/guards.keep" "$fx/patches/buzz/patches/hermes-opc-gateway-guards.patch"

# A patch whose target file is gone at the tag says so by name, instead of
# collapsing into "does NOT apply".
git -C "$h" checkout -q master 2>/dev/null || git -C "$h" checkout -q main
git -C "$h" checkout -q v2026.1.1 -- hermes_cli/gateway_runtime.py
git -C "$h" rm -q hermes_cli/gateway.py
git_tag "$h" v2026.6.6
git -C "$h" checkout -q v2026.1.1
run hermes v2026.6.6
expect_rc 1 "hermes guards target gone"
expect_out "gateway guards patch target GONE at v2026.6.6: hermes_cli/gateway.py" "hermes guards target gone"

# D3: the Cloud-only gate widening (or vanishing) is the signal to re-decide the
# standalone dashboard; an unrelated edit elsewhere in the file is not.
git -C "$h" checkout -q master 2>/dev/null || git -C "$h" checkout -q main
git -C "$h" checkout -q v2026.1.1 -- hermes_cli/gateway.py
printf '\n\ndef unrelated():\n    return 1\n' >> "$h/hermes_cli/web_routers/status.py"
git_tag "$h" v2026.6.7
git -C "$h" checkout -q v2026.1.1
run hermes v2026.6.7
expect_rc 0 "hermes D3 gate untouched"
expect_out "dashboard→Webapp move gate unchanged" "hermes D3 gate untouched"
git -C "$h" checkout -q master 2>/dev/null || git -C "$h" checkout -q main
sed -i 's/    if not stamped:/    if False:/' "$h/hermes_cli/web_routers/status.py"
git_tag "$h" v2026.6.8
git -C "$h" checkout -q v2026.1.1
run hermes v2026.6.8
expect_rc 1 "hermes D3 gate changed"
expect_out "dashboard→Webapp move gate CHANGED" "hermes D3 gate changed"

# ── shallow submodules: the commit count must be real or say it is not ────
# The submodules are shallow clones. Without the history between the two tags,
# rev-list counted 1 commit for Hermes v1.0.0..v1.0.1 (really 1545) and 4375 for
# Paperclip v2026.1202.0..v2026.1207.0 (really 465). A wrong number reads as
# data; "?" reads as a question.
git -C "$h" checkout -q master 2>/dev/null || git -C "$h" checkout -q main
printf 'x\n' > "$h/shallow-marker"
git_tag "$h" v2026.7.7
real="$(git -C "$h" rev-list --count v2026.1.1..v2026.7.7)"
mv "$h" "$h.full"
git clone -q --depth 1 --branch v2026.7.7 "file://$h.full" "$h" 2>/dev/null
git -C "$h" fetch -q --depth 1 origin tag v2026.1.1 2>/dev/null
git -C "$h" checkout -q v2026.1.1
[ "$(git -C "$h" rev-parse --is-shallow-repository)" = true ] || fail "shallow fixture is not shallow"
git -C "$h" remote set-url origin "file://$fx/no-such-origin"
run hermes v2026.7.7
expect_out "? commits" "shallow history, origin unreachable"
expect_no_out "1 commits" "shallow history, origin unreachable"
git -C "$h" remote set-url origin "file://$h.full"
run hermes v2026.7.7
expect_out "$real commits" "shallow history deepened from origin"
# Same commit on both sides: there is nothing to fetch, and git refuses a
# shallow-exclude fetch that would send nothing. Zero is known without asking.
run hermes v2026.1.1
expect_out "0 commits" "shallow history, target is the pin"
rm -rf "$h"; mv "$h.full" "$h"

# ── paperclip: each build overlay must apply independently ──────────────
p="$fx/upstream/paperclip"
git_init "$p"
mkdir -p "$p/scripts" "$p/server" "$p/ui" "$p/packages/db/src/migrations" \
    "$p/packages/adapters/claude-local/src/server" "$p/server/src/services" \
    "$p/packages/paperclip-runner" "$fx/patches/paperclip/patches"
printf 'x\n' > "$p/package.json"
printf 'lock\n' > "$p/pnpm-lock.yaml"
printf 'workspace\n' > "$p/pnpm-workspace.yaml"
mkdir -p "$p/docker"
printf 'license\n' > "$p/docker/tailscale.LICENSE"
printf '{}\n' > "$p/packages/paperclip-runner/acpx-profiles.json"
printf '{}\n' > "$p/packages/paperclip-runner/antigravity-distributions.json"
printf 'x\n' > "$p/scripts/docker-entrypoint.sh"
printf 'x\n' > "$p/server/keep"; printf 'x\n' > "$p/ui/keep"
printf 'FROM scratch\n' > "$p/Dockerfile"
printf 'CREATE TABLE a();\n' > "$p/packages/db/src/migrations/0001_a.sql"
printf 'export const config = {};\n' > "$p/packages/adapters/claude-local/src/server/acp.ts"
printf 'export const runtimeTools = true;\n' > "$p/server/src/services/heartbeat.ts"
printf 'probe\n' > "$p/packages/adapters/claude-local/src/server/probe.ts"
printf 'harness\n' > "$p/server/src/services/harness.ts"
printf 'unassigned\n' > "$p/server/src/services/comment-wake.ts"
printf 'terminal\n' > "$p/packages/paperclip-runner/terminal.ts"
cat > "$fx/patches/paperclip/patches/omp-acpx-runtime-env.patch" <<'EOF'
--- a/packages/adapters/claude-local/src/server/acp.ts
+++ b/packages/adapters/claude-local/src/server/acp.ts
@@ -1 +1,2 @@
 export const config = {};
+export const env = {};
EOF
cat > "$fx/patches/paperclip/patches/task-bound-runtime-mcp.patch" <<'EOF'
--- a/server/src/services/heartbeat.ts
+++ b/server/src/services/heartbeat.ts
@@ -1 +1,2 @@
 export const runtimeTools = true;
+export const scoped = true;
EOF
cat > "$fx/patches/paperclip/patches/custom-acp-command-probe.patch" <<'EOF'
--- a/packages/adapters/claude-local/src/server/probe.ts
+++ b/packages/adapters/claude-local/src/server/probe.ts
@@ -1 +1,2 @@
 probe
+skip-probe
EOF
cat > "$fx/patches/paperclip/patches/harness-health-verification.patch" <<'EOF'
--- a/server/src/services/harness.ts
+++ b/server/src/services/harness.ts
@@ -1 +1,2 @@
 harness
+accept-health
EOF
cat > "$fx/patches/paperclip/patches/unassigned-comment-wake.patch" <<'EOF'
--- a/server/src/services/comment-wake.ts
+++ b/server/src/services/comment-wake.ts
@@ -1 +1,2 @@
 unassigned
+wake-previous-assignee
EOF
cat > "$fx/patches/paperclip/patches/acpx-terminal-projection.patch" <<'EOF'
--- a/packages/paperclip-runner/terminal.ts
+++ b/packages/paperclip-runner/terminal.ts
@@ -1 +1,2 @@
 terminal
+closed-projection
EOF
mkdir -p "$p/patches"
printf 'package-env\n' > "$p/patches/acpx@0.22.0.patch"
cat > "$fx/patches/paperclip/patches/acpx-terminal-env.patch" <<'EOF'
--- a/patches/acpx@0.22.0.patch
+++ b/patches/acpx@0.22.0.patch
@@ -1 +1,2 @@
 package-env
+scoped-terminal-env
EOF
printf 'assistant-ingress\n' > "$p/server/src/app.ts"
cat > "$fx/patches/paperclip/patches/disable-public-assistant-mcp.patch" <<'EOF'
--- a/server/src/app.ts
+++ b/server/src/app.ts
@@ -1 +1,2 @@
 assistant-ingress
+disabled-by-default
EOF
git_tag "$p" v1.0.0
printf 'CREATE TABLE b();\n' > "$p/packages/db/src/migrations/0002_b.sql"
git_tag "$p" v1.1.0
git -C "$p" checkout -q v1.0.0
run paperclip v1.1.0
expect_rc 0 "paperclip overlays apply"
git -C "$p" checkout -q v1.0.0
rm "$p/packages/paperclip-runner/antigravity-distributions.json"
git_tag "$p" runner-manifest-missing
git -C "$p" checkout -q v1.0.0
run paperclip runner-manifest-missing
expect_rc 1 "paperclip runner manifest required by Docker COPY"
expect_out "build input GONE at runner-manifest-missing: packages/paperclip-runner/antigravity-distributions.json" "paperclip runner manifest required by Docker COPY"
for overlay in omp-acpx-runtime-env task-bound-runtime-mcp acpx-terminal-env acpx-terminal-projection custom-acp-command-probe harness-health-verification unassigned-comment-wake disable-public-assistant-mcp; do
    git -C "$p" checkout -q v1.0.0
    if [ "$overlay" = task-bound-runtime-mcp ]; then
        printf 'export const runtimeTools = false;\n' > "$p/server/src/services/heartbeat.ts"
    elif [ "$overlay" = unassigned-comment-wake ]; then
        printf 'changed\n' > "$p/server/src/services/comment-wake.ts"
    elif [ "$overlay" = custom-acp-command-probe ]; then
        printf 'changed\n' > "$p/packages/adapters/claude-local/src/server/probe.ts"
    elif [ "$overlay" = harness-health-verification ]; then
        printf 'changed\n' > "$p/server/src/services/harness.ts"
    elif [ "$overlay" = acpx-terminal-env ]; then
        printf 'package-env changed\n' > "$p/patches/acpx@0.22.0.patch"
    elif [ "$overlay" = acpx-terminal-projection ]; then
        printf 'changed\n' > "$p/packages/paperclip-runner/terminal.ts"
    elif [ "$overlay" = disable-public-assistant-mcp ]; then
        printf 'changed\n' > "$p/server/src/app.ts"
    else
        printf 'export const config = {changed: true};\n' > "$p/packages/adapters/claude-local/src/server/acp.ts"
    fi
    git_tag "$p" "$overlay-drift"
    git -C "$p" checkout -q v1.0.0
    run paperclip "$overlay-drift"
    expect_rc 1 "paperclip $overlay context moved"
    expect_out "$overlay overlay patch does NOT apply" "paperclip $overlay context moved"
done

# ── tencentdb: the overlay patch must be dry-run against the NEW tag ─────
t="$fx/upstream/tencentdb-agent-memory"
git_init "$t"
mkdir -p "$t/MemoryCore/src/metadata/router" "$t/MemoryProxy/src/db" \
    "$t/MemoryProxy/src/storage" "$t/deploy/panel-knowledge-combined" \
    "$t/MemoryPanel" "$t/MemoryKnowledge" "$t/MemoryCore/src/gateway"
sch="$t/MemoryCore/src/metadata/router/v3-meta-schemas.ts"
cat > "$sch" <<'EOF'
// header
import { z } from "zod";

export const teamCreateSchema = z.object({
  name: nonEmpty,
  owner_user_id: nonEmpty,
});
EOF
printf 'x\n' > "$t/MemoryProxy/src/db/binding-repo.ts"
printf 'x\n' > "$t/MemoryProxy/src/storage/key-utils.ts"
printf 'x\n' > "$t/MemoryCore/src/gateway/config.ts"
printf 'FROM scratch\n' > "$t/MemoryCore/Dockerfile"
printf 'FROM scratch\n' > "$t/MemoryProxy/Dockerfile"
printf 'FROM scratch\n' > "$t/deploy/panel-knowledge-combined/Dockerfile"
printf 'x\n' > "$t/deploy/panel-knowledge-combined/start-combined.sh"
printf 'x\n' > "$t/MemoryPanel/keep"; printf 'x\n' > "$t/MemoryKnowledge/keep"
for context in MemoryCore MemoryProxy MemoryKnowledge; do
    mkdir -p "$t/$context/src"
    printf 'export const headers = {};\n' > "$t/$context/src/headers.ts"
done
for context in MemoryCore MemoryProxy; do
    mkdir -p "$fx/patches/tencentdb-agent-memory/$context/patches"
    cat > "$fx/patches/tencentdb-agent-memory/$context/patches/opencode-session-headers.patch" <<'EOF'
--- a/src/headers.ts
+++ b/src/headers.ts
@@ -1 +1,2 @@
 export const headers = {};
+export const sessionHeader = "x-opencode-session";
EOF
done
mkdir -p "$fx/patches/tencentdb-agent-memory/patches"
cp "$fx/patches/tencentdb-agent-memory/MemoryCore/patches/opencode-session-headers.patch" \
    "$fx/patches/tencentdb-agent-memory/patches/knowledge-opencode-session-headers.patch"
git_tag "$t" v1.0.0

mkdir -p "$fx/patches/tencentdb-agent-memory/MemoryCore/patches"
cat > "$fx/patches/tencentdb-agent-memory/MemoryCore/patches/v3-meta-schemas.patch" <<'EOF'
--- a/src/metadata/router/v3-meta-schemas.ts
+++ b/src/metadata/router/v3-meta-schemas.ts
@@ -3,5 +3,6 @@

 export const teamCreateSchema = z.object({
+  team_id: z.string().min(1).optional(),
   name: nonEmpty,
   owner_user_id: nonEmpty,
 });
EOF

# An upstream tag that only ADDS elsewhere: the patch still applies → clean.
cat >> "$sch" <<'EOF'

export const userCreateWithKeySchema = z.object({ username: nonEmpty });
EOF
git_tag "$t" v1.1.0
git -C "$t" checkout -q v1.0.0
run tencentdb v1.1.0
expect_rc 0 "tencentdb overlay still applies"
expect_out "overlay patch applies cleanly" "tencentdb overlay still applies"

# An upstream tag that edits the hunk context: the patch must NOT be guessed at.
git -C "$t" checkout -q master 2>/dev/null || git -C "$t" checkout -q main
sed -i 's/  name: nonEmpty,/  name: nonEmptyString,/' "$sch"
git_tag "$t" v1.2.0
git -C "$t" checkout -q v1.0.0
run tencentdb v1.2.0
expect_rc 1 "tencentdb overlay context moved"
expect_out "does NOT apply" "tencentdb overlay context moved"

# Header overlays are independent build blockers even when the schema applies.
for context in MemoryCore MemoryProxy MemoryKnowledge; do
    git -C "$t" checkout -q v1.0.0
    printf 'export const headers = {changed: true};\n' > "$t/$context/src/headers.ts"
    git_tag "$t" "headers-$context"
    git -C "$t" checkout -q v1.0.0
    run tencentdb "headers-$context"
    expect_rc 1 "tencentdb $context header overlay context moved"
    expect_out "$context session-header overlay patch does NOT apply" \
        "tencentdb $context header overlay context moved"
done

# A session-binding key format change orphans every existing binding.
git -C "$t" checkout -q master 2>/dev/null || git -C "$t" checkout -q main
git -C "$t" checkout -q v1.0.0 -- "MemoryCore/src/metadata/router/v3-meta-schemas.ts"
printf 'flattened\n' > "$t/MemoryProxy/src/storage/key-utils.ts"
git_tag "$t" v1.3.0
git -C "$t" checkout -q v1.0.0
run tencentdb v1.3.0
expect_rc 1 "tencentdb binding format change"
expect_out "session-binding key format CHANGED" "tencentdb binding format change"

# The hub is built from deploy/panel-knowledge-combined because upstream's own
# MemoryKnowledge/Dockerfile is broken; losing it silently is unbuildable.
git -C "$t" checkout -q master 2>/dev/null || git -C "$t" checkout -q main
git -C "$t" rm -rq deploy/panel-knowledge-combined
git_tag "$t" v1.4.0
git -C "$t" checkout -q v1.0.0
run tencentdb v1.4.0
expect_rc 1 "tencentdb hub build context removed"
expect_out "deploy/panel-knowledge-combined/ gone" "tencentdb hub build context removed"

echo "PASS  preflight refuses to report on unusable input (exit 2)"
echo "PASS  buzz migration-set shape (additions clean, edits fatal)"
echo "PASS  hermes _config_version drift names the exact ladder steps"
echo "PASS  hermes private argv helpers tracked"
echo "PASS  tencentdb overlay patch dry-run against the target tag"
echo "PASS  tencentdb binding format + hub build context"
echo "PASS  paperclip lock/runtime overlays independently reject context drift"

# ── probe lists match the builds ─────────────────────────────────────────
# Every probe gap so far was a list that drifted from what the Dockerfile
# actually applies (three buzz overlays were never probed). Compare the real
# Dockerfiles with the real preflight: order matters where the build stacks
# patches on one tree (buzz builder, hermes source), membership where it does
# not (paperclip applies its overlays in separate stages).
dockerfile_patches() { # <Dockerfile> → patch basenames in first-application order
    grep -oE '< /tmp/[A-Za-z0-9@._-]+\.patch' "$REPO_ROOT/$1" | sed 's#< /tmp/##; s#\.patch$##' | awk '!seen[$0]++'
}
preflight_section() { # <component> → that case arm of the real preflight
    awk -v arm="$1)" '$0 == arm {on=1; next} on && /^  ;;$/ {exit} on' "$REPO_ROOT/scripts/upgrade-preflight.sh"
}
chain_of() { # <component> → patch basenames named in probe_patch_chain specs, in order
    preflight_section "$1" | grep -oE '\|patches/[a-z]+/patches/[A-Za-z0-9._-]+\.patch\|' | sed 's#.*/##; s#\.patch|$##'
}
want="$(dockerfile_patches patches/buzz/Dockerfile | grep -v '^hermes-')"
got="$(chain_of buzz)"
[ "$want" = "$got" ] || fail "buzz probe chain differs from patches/buzz/Dockerfile:
  Dockerfile: $(echo $want)
  preflight:  $(echo $got)"
want="$(dockerfile_patches patches/hermes/Dockerfile)"
got="$(chain_of hermes)"
[ "$want" = "$got" ] || fail "hermes probe chain differs from patches/hermes/Dockerfile:
  Dockerfile: $(echo $want)
  preflight:  $(echo $got)"
[ "$want" = "$(dockerfile_patches patches/buzz/Dockerfile | grep '^hermes-')" ] || \
    fail "patches/buzz/Dockerfile applies the hermes patches in a different order than patches/hermes/Dockerfile"
want="$(dockerfile_patches patches/paperclip/Dockerfile | grep -v '@' | sort)"
got="$(preflight_section paperclip | sed -n 's/^ *for overlay in \(.*\); do$/\1/p' | tr ' ' '\n' | sort)"
[ "$want" = "$got" ] || fail "paperclip overlay probes differ from patches/paperclip/Dockerfile:
  Dockerfile: $(echo $want)
  preflight:  $(echo $got)"
echo "PASS  preflight probes exactly the patches the Dockerfiles apply"
