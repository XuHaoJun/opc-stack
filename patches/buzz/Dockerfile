# syntax=docker/dockerfile:1.19
#
# OPC stack image for Buzz — adapted from the upstream ghcr.io/block/buzz
# Dockerfile (tag desktop-v0.5.30). Changes vs upstream:
#   1. Also builds `buzz-acp` and the `buzz` CLI so a companion container can
#      bridge the relay to an ACP agent (Hermes front door).
#   2. Runs as root inside the container (self-hosted, host-isolated; the
#      container still has no privileged access to the host).
#   3. Adds a single-user Nix installation whose store lives on the /nix
#      volume: OS-level tools installed with `nix profile install` survive
#      `docker compose down`/`up` and container recreation.
#
# Targets:
#   opc-relay     — the Buzz relay (Postgres + Redis + S3-backed media)
#   opc-frontdoor — buzz-acp + buzz CLI + Hermes (resident gateway + Webapp, ACP) in one box

# Must match `rust-toolchain.toml` at the pinned tag (1.98.1 at desktop-v0.5.30).
# A lower base image still builds — rustup would download the pinned toolchain —
# but then the build pays for two toolchains and the image comment lies.
ARG RUST_VERSION=1.98.1
ARG NODE_VERSION=24
ARG DEBIAN_VERSION=bookworm

ARG EXTRA_CA_CERTS=
ARG NPM_REGISTRY=
# Shared nix seed image (compose passes the IMAGE_PREFIX-qualified name).
# Declared globally so FROM ${NIX_SEED_IMAGE} expands; the `nix-seed` stage
# below materializes it for COPY --from (which cannot expand variables).
ARG NIX_SEED_IMAGE=opc/nix-seed:local

# ─── Stage 1: cargo-chef base ───────────────────────────────────────────────
FROM rust:${RUST_VERSION}-${DEBIAN_VERSION} AS chef
ARG EXTRA_CA_CERTS
COPY --chmod=0644 ${EXTRA_CA_CERTS:-Dockerfile} /tmp/extra-ca/src
RUN if [ -n "${EXTRA_CA_CERTS}" ]; then \
        cp /tmp/extra-ca/src /usr/local/share/ca-certificates/extra-proxy-ca.crt \
        && update-ca-certificates \
        && echo "CARGO_HTTP_CAINFO=/etc/ssl/certs/ca-certificates.crt" >> /etc/environment; \
    fi
ENV CARGO_HTTP_CAINFO=/etc/ssl/certs/ca-certificates.crt
RUN cargo install cargo-chef --locked --version 0.1.71
WORKDIR /build

# ─── Stage 2: plan dependency graph ─────────────────────────────────────────
FROM chef AS planner
# opc/ (OPC overlay, synced from patches/) is copied explicitly in the
# runtime stage; excluding it keeps entrypoint/script edits from
# invalidating the planner/builder cache layers.
COPY --exclude=opc . .
RUN cargo chef prepare --recipe-path recipe.json

# ─── Stage 3: cook dependencies, then build the binaries ────────────────────
FROM chef AS builder
# `cmake` is not for our targets: `cargo chef cook` covers the whole workspace,
# and since desktop-v0.5.29 the workspace carries the Huddle audio crates
# (`buzz-voice` → `opusic-sys`, a cmake build script). Upstream's own Dockerfile
# gained the same line at that tag.
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        build-essential \
        cmake \
        pkg-config \
        libssl-dev \
        ca-certificates \
        git \
        patch \
    && rm -rf /var/lib/apt/lists/*
ENV CARGO_PROFILE_RELEASE_DEBUG=line-tables-only
COPY --from=planner /build/recipe.json recipe.json
RUN cargo chef cook --release --recipe-path recipe.json
COPY --exclude=opc . .
# NIP-OA owner attestation signer: stdin-only helper (patches/buzz/opc-nip-oa-sign.rs),
# built as a buzz-sdk example so it links the SDK without a new crate. Its unit
# tests run here, inside the image build, before the binary is produced.
COPY opc/opc-nip-oa-sign.rs crates/buzz-sdk/examples/opc_nip_oa_sign.rs
RUN cargo test --release --locked -p buzz-sdk --example opc_nip_oa_sign \
    && cargo build --release --locked -p buzz-sdk --example opc_nip_oa_sign
# Memory ingress: buzz-acp attaches the event identity of each prompt section as
# ACP `_meta` (patches/buzz/patches/opc-memory-ingress-meta.patch). Applied with
# --fuzz=0 so an upstream move of the hunk context stops the build instead of
# silently shipping prompts with no provenance — the front door's memory ingress
# drops a prompt with no `memoryEvents`, so unprompted drift would read as
# "nothing to remember" rather than as a failure. Its unit tests run here, inside
# the image build, before the binary is produced; they also drop
# $CARGO_TARGET_DIR/opc-memory-ingress-dump.json, which tests/memory-ingress-meta.sh
# compares against tests/fixtures/buzz-acp-prompt-blocks.json.
COPY opc/patches/opc-memory-ingress-meta.patch /tmp/
# `cargo test <filter>` exits 0 when the filter matches NOTHING, so a stale build
# ("0 tests, ok") would look like a pass and ship a binary without the metadata.
# Note the per-target output legitimately contains "running 0 tests" for targets the
# filter does not match, so assert on the count of PASSED tests, not on that string.
# The dump assertion is the artifact-level check: the tests write the payloads they
# actually built, and the key must be in what they wrote.
RUN patch -p1 --fuzz=0 --no-backup-if-mismatch < /tmp/opc-memory-ingress-meta.patch \
    && (cargo test --release --locked -p buzz-acp memory_ingress_meta_tests > /tmp/ingress-tests.log 2>&1 \
        || { cat /tmp/ingress-tests.log; exit 1; }) \
    && grep -Eq "test result: ok\. [1-9][0-9]* passed" /tmp/ingress-tests.log \
    && grep -q '"memoryEvents"' target/opc-memory-ingress-dump.json
# OPC event gate: two patches, one build-time gate each.
#
#  * opc-event-tag-cli   — `buzz messages send --tag K=V`, so the event bridge can
#    stamp verifiable provenance (the CLI hardcodes its tag set otherwise).
#  * opc-event-gate     — buzz-acp admits a tagged system event only from a
#    configured author and only once per event id, and ignores untagged chat from
#    listed agent identities. Both decisions are about whether a turn happens, so
#    they cannot live in a prompt.
#
# Same contract as the memory-ingress patch above: `--fuzz=0` so upstream drift
# stops the build, and the unit tests run here because `cargo test <filter>`
# exits 0 when the filter matches nothing — a stale "0 tests, ok" must not ship.
COPY opc/patches/opc-event-tag-cli.patch opc/patches/opc-event-gate.patch /tmp/
RUN patch -p1 --fuzz=0 --no-backup-if-mismatch < /tmp/opc-event-tag-cli.patch \
    && patch -p1 --fuzz=0 --no-backup-if-mismatch < /tmp/opc-event-gate.patch \
    && (cargo test --release --locked -p buzz-cli opc_tag_tests > /tmp/opc-tag-tests.log 2>&1 \
        || { cat /tmp/opc-tag-tests.log; exit 1; }) \
    && grep -Eq "test result: ok\. [1-9][0-9]* passed" /tmp/opc-tag-tests.log \
    && (cargo test --release --locked -p buzz-acp opc_event_gate_tests > /tmp/opc-gate-tests.log 2>&1 \
        || { cat /tmp/opc-gate-tests.log; exit 1; }) \
    && grep -Eq "test result: ok\. [1-9][0-9]* passed" /tmp/opc-gate-tests.log
# NIP-29 delete: the room-facing tombstone (kind 40099 "message_deleted") is for
# moderation only. An author retracting their own event emits the kind 9005
# alone — every client already drops the target from its own timeline from that
# event, so the tombstone only ever added a permanent "removed a message" system
# row per self-delete (test probes and agents alike). A different actor, or any
# moderation metadata, still announces itself.
#
# No in-build test gate here, unlike the patches above: the relay's lib-test
# target `include_str!`s `docs/nips/NIP-MP.fixtures.json`, and `.dockerignore`
# deliberately keeps `docs/` out of the build context. `--fuzz=0` is the drift
# gate — any upstream move of these hunks stops the build. The predicate's unit
# tests run with `cargo test -p buzz-relay --lib self_delete` on a full checkout.
COPY opc/patches/opc-self-delete-tombstone.patch /tmp/
RUN patch -p1 --fuzz=0 --no-backup-if-mismatch < /tmp/opc-self-delete-tombstone.patch
RUN cargo build --release --locked -p buzz-relay --bin buzz-relay \
                                   -p buzz-admin --bin buzz-admin \
                                   -p buzz-pair-relay --bin buzz-pair-relay \
                                   -p buzz-acp --bin buzz-acp \
                                   -p buzz-cli --bin buzz

FROM builder AS stripped-binaries
RUN strip target/release/buzz-relay \
    && strip target/release/buzz-admin \
    && strip target/release/buzz-pair-relay \
    && strip target/release/buzz-acp \
    && strip target/release/buzz \
    && strip target/release/examples/opc_nip_oa_sign

# ─── Stage 4: web bundle (pnpm + vite) ──────────────────────────────────────
FROM node:${NODE_VERSION}-${DEBIAN_VERSION}-slim AS web-builder
WORKDIR /build
ARG EXTRA_CA_CERTS
COPY --chmod=0644 ${EXTRA_CA_CERTS:-Dockerfile} /tmp/extra-ca/src
RUN if [ -n "${EXTRA_CA_CERTS}" ]; then \
        apt-get update && apt-get install -y --no-install-recommends ca-certificates \
        && cp /tmp/extra-ca/src /usr/local/share/ca-certificates/extra-proxy-ca.crt \
        && update-ca-certificates \
        && rm -rf /var/lib/apt/lists/*; \
    fi
ENV NODE_EXTRA_CA_CERTS=/etc/ssl/certs/ca-certificates.crt
ARG NPM_REGISTRY
ENV COREPACK_NPM_REGISTRY=${NPM_REGISTRY}
RUN if [ -n "${NPM_REGISTRY}" ]; then \
        echo "registry=${NPM_REGISTRY}" > /build/.npmrc \
        && echo "COREPACK_INTEGRITY_KEYS=0" >> /etc/environment; \
    fi
ENV COREPACK_INTEGRITY_KEYS=${NPM_REGISTRY:+0}
RUN corepack enable
COPY package.json pnpm-lock.yaml pnpm-workspace.yaml ./
COPY patches/ patches/
COPY web/package.json web/
COPY admin-web/package.json admin-web/
RUN pnpm install --frozen-lockfile --filter buzz-web --filter buzz-admin-web
COPY web/ web/
# web/vite.config.ts resolves `../previews/invite-video/${source}` at build time
# (invite-link preview video + poster); without these the vite build fails.
COPY previews/invite-video/buzz-invite-loop.mp4 previews/invite-video/buzz-invite-poster.png previews/invite-video/
COPY admin-web/ admin-web/
RUN pnpm -C web build && pnpm -C admin-web build

# ─── Stage 5: shared runtime ────────────────────────────────────────────────
FROM debian:${DEBIAN_VERSION}-slim AS runtime-base

# `python3` is not for the relay: the OPC seed scripts that run in this image's
# containers (`opc-model-seed.sh`, sourced by every entrypoint) parse and emit
# YAML/JSON with it — `opc_yaml_quote` is a one-line python3 call. It was a
# latent hole until 2026-11-14: the one-shots that run these scripts had exited
# 0 before the model-seed work landed, and compose never re-runs a completed
# one-shot, so only `--force-recreate` (i.e. an upgrade) exposed it as
# `python3: not found` / exit 127.
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        ca-certificates \
        curl \
        git \
        openssl \
        python3 \
        xz-utils \
    && rm -rf /var/lib/apt/lists/* \
    && groupadd --system --gid 1000 buzz \
    && useradd  --system --uid 1000 --gid 1000 --home-dir /var/lib/buzz \
                --create-home --shell /usr/sbin/nologin buzz

COPY --from=web-builder /build/web/dist                 /srv/buzz/web
COPY --from=web-builder /build/admin-web/dist           /srv/buzz/admin-web

ENV BUZZ_WEB_DIR=/srv/buzz/web \
    BUZZ_ADMIN_WEB_DIR=/srv/buzz/admin-web

EXPOSE 3000 8080 9102

RUN mkdir -p /data/git && chown buzz:buzz /data/git

# ─── Stage 6: relay + tooling image (OPC) ───────────────────────────────────
# Seed image alias: COPY --from cannot expand variables (BuildKit), so the
# global NIX_SEED_IMAGE ARG (compose passes the IMAGE_PREFIX-qualified name)
# is materialized as a stage and copied from by name.
FROM ${NIX_SEED_IMAGE} AS nix-seed

FROM runtime-base AS opc-relay
COPY --from=stripped-binaries /build/target/release/buzz-relay /usr/local/bin/buzz-relay
COPY --from=stripped-binaries /build/target/release/buzz-admin /usr/local/bin/buzz-admin
COPY --from=stripped-binaries /build/target/release/buzz-pair-relay /usr/local/bin/buzz-pair-relay
COPY --from=stripped-binaries /build/target/release/buzz-acp /usr/local/bin/buzz-acp
COPY --from=stripped-binaries /build/target/release/buzz /usr/local/bin/buzz
# NIP-OA owner attestation signer (network-isolated; secret only ever on stdin).
COPY --from=stripped-binaries /build/target/release/examples/opc_nip_oa_sign /usr/local/bin/opc-nip-oa-sign
# OPC tooling: nix seed helpers + entrypoints.
COPY opc/nix-seed.sh /usr/local/bin/opc-nix-seed.sh
COPY opc/opc-model-seed.sh /usr/local/bin/opc-model-seed.sh
COPY opc/opc-mise-seed.sh /usr/local/bin/opc-mise-seed.sh
COPY opc/opc-gh-seed.sh /usr/local/bin/opc-gh-seed.sh
COPY opc/buzz-entrypoint.sh /usr/local/bin/buzz-entrypoint.sh
COPY opc/frontdoor-entrypoint.sh /usr/local/bin/frontdoor-entrypoint.sh
# Agent spawn wrapper: buzz-acp runs it as root, it drops to the hermes
# runtime uid (10000) so the shared frontdoor-hermes home stays single-owner
# (root-owned state.db is read-only for hermes-dashboard → warning spam).
COPY opc/opc-hermes-acp.sh /usr/local/libexec/hermes
COPY opc/opc-register-agent.sh /usr/local/bin/opc-register-agent.sh
COPY opc/generate-keys.sh /usr/local/bin/opc-generate-keys.sh
COPY opc/add-member.sh /usr/local/bin/opc-add-member.sh
# Deterministic Paperclip API/workspace client shared by relay and front door.
COPY opc/opc-paperclip /usr/local/bin/opc-paperclip
RUN chmod +x /usr/local/bin/opc-nix-seed.sh /usr/local/bin/opc-model-seed.sh \
             /usr/local/bin/opc-mise-seed.sh \
             /usr/local/bin/opc-gh-seed.sh \
             /usr/local/bin/buzz-entrypoint.sh \
             /usr/local/bin/frontdoor-entrypoint.sh /usr/local/bin/opc-generate-keys.sh \
             /usr/local/bin/opc-add-member.sh /usr/local/bin/opc-paperclip \
             /usr/local/libexec/hermes

# Shared seed (nix + 12 tools) built once in patches/nix-seed (compose
# service `nix-seed`); a tool-list change rebuilds only that image.
# `nixagents` (gid 3000) is how an unprivileged agent gets write access to
# the shared nix profile on the opc-nix volume. The GID must be identical
# across every image: the volume is shared, so the kernel compares the
# NUMBER, not the name. Unifying the runtime UIDs instead was rejected —
# paperclip's uid 1000 belongs to the upstream node base image, and the
# existing home volumes are owned by the current uids (invariant 3b).
RUN groupadd -r nixbld \
    && useradd -r -g nixbld -d /var/empty -s /usr/sbin/nologin nixbld1 \
    && gpasswd -a nixbld1 nixbld \
    && groupadd -g 3000 nixagents \
    && mkdir -m 0755 /nix
COPY --from=nix-seed /nix-seed /nix-seed

# PATH order is load-bearing. The seed (system) profile stays FIRST so an
# agent cannot shadow a system tool: nix-seed self-heal checks the system
# profile by path, but everything else on the stack resolves through PATH.
# The shared agent profile follows it — installed once, present in every
# container — and /nix/var/nix/opc-bin carries the nix-add/nix-rm/nix-list
# wrappers the daemon publishes onto the volume.
ENV PATH="/nix/var/nix/profiles/per-user/root/profile/bin:/nix/var/nix/profiles/opc-agents/profile/bin:/nix/var/nix/opc-bin:/nix/var/nix/profiles/default/bin:${PATH}:/opt/mise/shims" \
    NIX_PROFILES="/nix/var/nix/profiles/default /nix/var/nix/profiles/per-user/root /nix/var/nix/profiles/opc-agents/profile" \
    NIX_USER_CONF_FILES="/nix/etc/nix/nix.conf" \
    NIX_SSL_CERT_FILE="/etc/ssl/certs/ca-certificates.crt"

# Login shells re-derive PATH from /etc/profile and drop the ENV above — a
# pre-existing gap (`bash -lc 'jq --version'` already failed here) that now
# also hides nix-add. profile.d puts the same entries back, idempotently.
RUN printf '%s\n' \
    '_opc="/nix/var/nix/profiles/per-user/root/profile/bin:/nix/var/nix/profiles/opc-agents/profile/bin:/nix/var/nix/opc-bin:/nix/var/nix/profiles/default/bin"' \
    'case ":$PATH:" in' \
    '    *":/nix/var/nix/opc-bin:"*) ;;' \
    '    *) PATH="$_opc:$PATH:/opt/mise/shims" ;;' \
    'esac' \
    'export PATH' \
    'unset _opc' \
    > /etc/profile.d/opc-nix.sh

# mise-managed toolchains live on the persistent *-mise volume (opc-mise-seed.sh).
# /opt/mise/shims is on the image PATH tail (baked node stays authoritative) so
# docker exec sessions also reach omp/rustc/cargo once the volume is seeded.
ENV MISE_DATA_DIR=/opt/mise \
    MISE_CACHE_DIR=/opt/mise/cache \
    MISE_CONFIG_DIR=/opt/mise/config

WORKDIR /var/lib/buzz
ENTRYPOINT ["/usr/local/bin/buzz-entrypoint.sh"]
CMD ["/usr/local/bin/buzz-relay"]

# ─── Stage 7: Buzz front door (buzz-acp + Hermes gateway/ACP) ───────────────
# Hermes Agent installed from the upstream release tag on the git clone in the
# hermes-src stage below — that line is the single source of truth, and
# scripts/upgrade.sh rewrites it (plus --base-version, --display-version and the
# image-provenance "version" further down). Do NOT repeat the version in this
# comment: a version written here is guaranteed to drift (it sat at v2026.8.13
# while the clone had moved to v2026.8.19).
# Installed from git rather than PyPI because the published hermes-agent
# package lags the release tags.
# Build-only bootstrap: Bookworm's Python 3.11.2 lacks tarfile's safe filter
# API. Mount this newer interpreter for provisioning, never copy it to runtime.
FROM python:3.14.7-slim-bookworm@sha256:82bc3c539b8813ada9d68c63b40158fa002f7f33de9bf3312a3dfdc0620dff56 AS hermes-pm-bootstrap

# Patched Hermes source, shared by the Webapp build and the runtime below.
# Strict application (--fuzz=0) makes upstream drift a build error. Same order
# as tests/hermes-patches.sh and patches/hermes/Dockerfile.
FROM hermes-pm-bootstrap AS hermes-src
COPY opc/patches/hermes-acp-memory-ingress.patch opc/patches/hermes-opc-gateway-guards.patch /tmp/
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates git patch \
    && rm -rf /var/lib/apt/lists/* \
    && git clone --depth 1 --branch v1.0.1 \
        https://github.com/NousResearch/hermes-agent.git /opt/hermes-src \
    && (cd /opt/hermes-src \
        && patch -p1 --fuzz=0 --no-backup-if-mismatch < /tmp/hermes-acp-memory-ingress.patch \
        && patch -p1 --fuzz=0 --no-backup-if-mismatch < /tmp/hermes-opc-gateway-guards.patch)

# The Webapp (browser-hosted Desktop) bundle the resident gateway serves on
# :9120. Built with the release's own recipe and its PM-pinned node + pnpm, in a
# stage of its own: only dist-webapp reaches the runtime, served as a packaged
# bundle (HERMES_WEBAPP_DIST — never rebuilt or marked stale at runtime).
FROM hermes-src AS hermes-webapp
WORKDIR /opt/hermes-src
ENV HERMES_RUNTIME_DIR=/opt/hermes-webapp-tools
# PM's node needs libatomic1; without it PM falls back to its own apt-get.
RUN apt-get update \
    && apt-get install -y --no-install-recommends libatomic1 \
    && rm -rf /var/lib/apt/lists/*
RUN python3 -c 'from pathlib import Path; from pm import ensure, installed_package; [ensure(name, explicit=True) for name in ("npm", "pnpm")]; [Path("/usr/local/bin", command).symlink_to(installed_package(package).binary) for command, package in (("node", "node"), ("pnpm", "pnpm"))]' \
    && node --version && pnpm --version
RUN node apps/desktop/scripts/build-webapp.mjs --deps-only \
    && node apps/desktop/scripts/build-webapp.mjs \
    && test -f apps/desktop/dist-webapp/index.html

FROM opc-relay AS opc-frontdoor

# Both overlays stay in /tmp: the hermes image applies the same files
# (patches/hermes/Dockerfile: COPY --from=buzz-cli /tmp/...).
COPY opc/patches/hermes-acp-memory-ingress.patch opc/patches/hermes-opc-gateway-guards.patch /tmp/

# The mounted bootstrap interpreter only provisions PM. Runtime Python and
# tool versions come exclusively from the release's sha-verified PM lock.
ENV HERMES_RUNTIME_DIR=/opt/hermes-src/tools \
    CC=gcc CXX=g++
RUN apt-get update \
    && apt-get install -y --no-install-recommends python3 git gcc g++ make libffi-dev libatomic1 util-linux \
    && rm -rf /var/lib/apt/lists/*
COPY --from=hermes-src /opt/hermes-src /opt/hermes-src
WORKDIR /opt/hermes-src
RUN --mount=type=bind,from=hermes-pm-bootstrap,source=/usr/local,target=/usr/local,ro \
    LD_LIBRARY_PATH=/usr/local/lib /usr/local/bin/python3 -c 'from pm import ensure; [ensure(name, explicit=True) for name in ("uv", "npm")]'
# The mount is gone before linking PM-owned runtime binaries into /usr/local.
RUN /usr/bin/python3 -c 'from pathlib import Path; from pm import installed_package; [Path("/usr/local/bin", command).symlink_to(installed_package(package).binary) for command, package in (("python3", "python"), ("node", "node"), ("npm", "npm"))]' \
    && python3 -c 'import shutil; from pathlib import Path; from pm import env_for; Path("/usr/local/bin/npx").symlink_to(shutil.which("npx", path=env_for("npm", base_env={})["PATH"]))' \
    && python3 -m pm.build_env --source /opt/hermes-src --python /usr/local/bin/python3 \
        --out /opt/hermes-src/.venv --sealed --record-selection --extra acp \
    && /opt/hermes-src/.venv/bin/python -c 'import sysconfig; from pathlib import Path; binding = Path(sysconfig.get_path("purelib")) / "hermes-agent.pth"; binding.write_text("/opt/hermes-src\n", encoding="utf-8"); binding.chmod(0o444)' \
    && python3 -c 'from pathlib import Path; from pm import stage_manager_runtime; from scripts.bundles.payload import seal_pm_runtime; root = Path("/opt/hermes-src"); python = Path("/usr/local/bin/python3").resolve(); stage_manager_runtime(python=python, destination=root / "pm-runtime", project=root / "pm"); seal_pm_runtime(root, python)' \
    && python3 scripts/write_install_stamp.py --output /opt/hermes-src/install-stamp.json \
        --commit "$(git rev-parse HEAD)" --base-version 1.0.1 --display-version 1.0.1 \
        --distance 0 --source opc --distribution docker --update-mechanism external --runtime-dir tools \
    && python3 -c 'import json; from pathlib import Path; root = Path("/opt/hermes-src"); path = root / "install-stamp.json"; stamp = json.loads(path.read_text()); stamp["pmRuntime"] = str(root / "pm-runtime"); path.write_text(json.dumps(stamp) + "\n"); (root / ".install_method").write_text("docker\n"); marker = Path("/etc/hermes/image-provenance.json"); marker.parent.mkdir(parents=True, exist_ok=True); marker.write_text(json.dumps({"schema":1,"deployment_kind":"image","manager":"docker","image":"opc/frontdoor","version":"1.0.1","revision":stamp["commit"]}) + "\n"); marker.chmod(0o444)' \
    && chmod 0644 /opt/hermes-src/tools/facts.json \
    && rm -f /opt/hermes-src/.venv/.lock /opt/hermes-src/pm-runtime/.lock

ENV PATH="/opt/hermes-src/.venv/bin:${PATH}" \
    HERMES_HOME=/opt/data \
    HERMES_WRITE_SAFE_ROOT=/opt/data \
    HERMES_PYTHON=/opt/hermes-src/.venv/bin/python \
    HERMES_DISABLE_LAZY_INSTALLS=1 \
    PYTHONUNBUFFERED=1 PYTHONDONTWRITEBYTECODE=1
WORKDIR /var/lib/buzz
# Exercise the sealed source binding from the actual launch directory and UID,
# not the checkout (which would hide a missing .pth through sys.path[0]).
RUN mkdir -p /opt/data && chown 10000:10000 /opt/data \
    && setpriv --reuid=10000 --regid=10000 --clear-groups env HOME=/opt/data \
        /opt/hermes-src/.venv/bin/python -c 'import os, sys, hermes_cli, acp_adapter.server, hermes_cli.opc_guards, gateway.opc_memory_stamp; assert os.getuid() == 10000; assert sys.version_info[:2] == (3, 14)' \
    && setpriv --reuid=10000 --regid=10000 --clear-groups env HOME=/opt/data \
        /opt/hermes-src/.venv/bin/hermes --version

# Webapp bundle (hermes-webapp stage above), served as packaged.
COPY --from=hermes-webapp /opt/hermes-src/apps/desktop/dist-webapp /opt/hermes-webapp
ENV HERMES_WEBAPP_DIST=/opt/hermes-webapp

# Managed scope (hermes_cli/managed_scope.py): deep-merged ON TOP of the home's
# config.yaml on every load; save_config strips its leaves from user writes.
# Kanban off, lazy installs off, Buzz platform off, and the Webapp + its
# sign-in. Root-owned 0444: the runtime uid cannot edit it. Must stay a
# superset of the hermes image's copy (scripts/prepare.sh enforces it).
COPY --chmod=0444 opc/managed-config.yaml /etc/hermes/config.yaml

# Resident gateway: supervisor (exit-code contract, gateway env) and the agent
# git identity it hands the gateway as a home-resident config file.
COPY --chmod=0755 opc/opc-gateway-supervisor.sh /usr/local/bin/opc-gateway-supervisor.sh
COPY --chmod=0755 opc/opc-agent-gitconfig.sh /usr/local/bin/opc-agent-gitconfig.sh
# git's credential helper `nostr` and gpg.x509.program `git-sign-nostr`: buzz-acp
# dispatches on argv0 (crates/buzz-acp/src/lib.rs run()), exactly the links
# git.rs puts in its temp dir. The supervisor prefixes this dir onto the
# gateway's PATH.
RUN mkdir -p /usr/local/libexec/opc-git \
    && ln -s /usr/local/bin/buzz-acp /usr/local/libexec/opc-git/git-credential-nostr \
    && ln -s /usr/local/bin/buzz-acp /usr/local/libexec/opc-git/git-sign-nostr

# memory_tencentdb MemoryProvider (TencentDB Knowledge Plane, PRD v10.1) —
# seeded into $HERMES_HOME/plugins/ at boot by frontdoor-entrypoint.sh.
COPY opc/memory_tencentdb/ /opt/hermes/memory_tencentdb/

# paperclip-api skill (GitHub integration) — seeded into $HERMES_HOME/skills/
# at boot by frontdoor-entrypoint.sh.
# Agent identity. SOUL.md is read by AIAgent itself (agent/system_prompt.py
# -> load_soul_md, scoped to the agent's own HERMES_HOME), which is why the
# delegation rule lives here and NOT in config.yaml's agent.system_prompt:
# that key is resolved by class HermesCLI in cli.py, so the ACP lane — the
# one the Buzz front door actually runs — never sees it.
COPY opc/SOUL.md /opt/hermes/SOUL.md
COPY opc/skills/paperclip-api/ /opt/hermes/skills/paperclip-api/

ENTRYPOINT ["/usr/local/bin/frontdoor-entrypoint.sh"]
CMD []
