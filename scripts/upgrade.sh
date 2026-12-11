#!/usr/bin/env bash
# Upgrade one component to a new upstream tag, then rebuild + redeploy.
#   scripts/upgrade.sh <buzz|hermes|paperclip|tencentdb> <tag>
#   e.g. scripts/upgrade.sh hermes v0.21.7
#
# Flow: preflight → fetch tags → verify tag exists upstream → clean stale
# patches from the submodule worktree → checkout the tag → record new submodule
# pointer → re-apply patches → rebuild + redeploy that component's services →
# assert the migrations actually advanced.
#
# Two things here are load-bearing and easy to "simplify" away:
#
#   * --force-recreate, for EVERY component. The bootstrap one-shots are what
#     reconcile skills, agent adapterConfig and meta-registry rows, and compose
#     does NOT re-run a one-shot whose container already exists and exited 0.
#     Without the flag, listing a bootstrap service in SERVICES does nothing at
#     all on an upgrade — which is exactly what buzz and tencentdb did.
#
#   * running tests/migrations.sh instead of printing a reminder. Every silent
#     upgrade failure this stack has hit (config ladder eating system_prompt, a
#     frozen schema overlay reverting upstream additions) leaves the stack
#     HEALTHY. connectivity.sh is green in all of them. A printed reminder is
#     not a gate.
#
# Hermes owns two images in this stack: the gateway/dashboard image and the
# Buzz frontdoor image, which bakes a Hermes ACP checkout. Upgrading Hermes
# aligns both pins and redeploys all three runtime services together.
# Hermes accepts stable numeric v-tags (date, semantic, and hotfix forms);
# prerelease suffixes remain forbidden for both the target and frontdoor pin.
#
# ⚠ patches/ were written against the pinned tag; a major upgrade may need
#   patch edits. Review `git -C upstream/<proj> log --oneline <old>..<tag>`
#   and adjust patches before rebuilding if in doubt.
set -euo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=scripts/tag-family.sh
. scripts/tag-family.sh

PROJ="${1:-}"
TAG="${2:-}"
if [ -z "$PROJ" ] || [ -z "$TAG" ]; then
  echo "usage: scripts/upgrade.sh <buzz|hermes|paperclip|tencentdb> <tag>"
  echo "  available tags: git -C upstream/<proj> ls-remote --tags origin"
  exit 1
fi

# Runtime services AND the bootstrap one-shots that reconcile durable state.
# The one-shots belong here, not in a second table: --force-recreate below is
# what makes them re-run, and it applies uniformly.
declare -A SERVICES=(
  [buzz]="buzz-keys buzz buzz-bootstrap frontdoor hermes-dashboard"
  [hermes]="buzz frontdoor hermes hermes-dashboard"
  [paperclip]="paperclip paperclip-bootstrap podenv"
  [tencentdb]="tencentdb-core tencentdb-bootstrap tencentdb-hub tencentdb-proxy"
)
# hermes recreates buzz (not rebuilt): buzz publishes the frontdoor's Webapp
# port (frontdoor runs in buzz's network namespace), and a port change only
# takes effect on a recreated buzz. frontdoor is recreated after it anyway.
# Dashboard uses the Hermes image but has no build section of its own.
# Hermes upgrades also rebuild frontdoor because its image bakes hermes-agent
# from the tag pinned in patches/buzz/Dockerfile.
declare -A BUILD_SERVICES=(
  [buzz]="buzz-keys buzz buzz-bootstrap frontdoor"
  [paperclip]="paperclip paperclip-bootstrap"
  [hermes]="frontdoor hermes"
)
if [ -z "${SERVICES[$PROJ]:-}" ]; then
  echo "unknown component '$PROJ' (pick from: ${!SERVICES[*]})"; exit 1
fi

# Component → submodule directory (tencentdb's submodule is NOT named after
# the component — same mismatch prepare.sh already handles).
declare -A SUBMODULE=(
  [buzz]=buzz
  [hermes]=hermes
  [paperclip]=paperclip
  [tencentdb]=tencentdb-agent-memory
)
UP="upstream/${SUBMODULE[$PROJ]}"

# ── preflight ────────────────────────────────────────────────────────────
# Read-only. Runs before anything is fetched, checked out, built or recreated,
# so a blocked or contested upgrade costs nothing. OPC_UPGRADE_ACK_FINDINGS=1
# is how the operator (or the upgrade skill, after its approval gate) records
# that the findings were read and accepted.
if [ "${OPC_UPGRADE_SKIP_PREFLIGHT:-}" = 1 ]; then
  echo "── preflight SKIPPED (OPC_UPGRADE_SKIP_PREFLIGHT=1) ──"
else
  set +e
  scripts/upgrade-preflight.sh "$PROJ" "$TAG"
  pf_rc=$?
  set -e
  case "$pf_rc" in
    0) ;;
    1)
      if [ "${OPC_UPGRADE_ACK_FINDINGS:-}" != 1 ]; then
        echo
        echo "preflight found things that need a decision. Nothing has been touched."
        echo "Re-run with OPC_UPGRADE_ACK_FINDINGS=1 once they are reviewed and accepted."
        exit 1
      fi
      echo "── preflight findings acknowledged (OPC_UPGRADE_ACK_FINDINGS=1) ──"
      ;;
    *)
      echo "preflight could not report (exit $pf_rc) — refusing to upgrade blind." >&2
      exit "$pf_rc"
      ;;
  esac
fi

echo "── fetch + verify tag ──"
git -C "$UP" fetch origin --tags --prune
if ! git -C "$UP" ls-remote --tags origin "refs/tags/$TAG" "refs/tags/$TAG^{}" | grep -q .; then
  echo "tag '$TAG' not found on upstream origin (see list above)"; exit 1
fi
# The stable tag at HEAD, not `git describe`: describe names whichever tag it
# meets first, which for Hermes v1.0.0 was the rc.3-v1.0.0 alias of the same
# commit (scripts/tag-family.sh).
OLD="$(opc_head_pin_tag "$UP")"
[ -n "$OLD" ] || OLD="$(git -C "$UP" describe --tags --always)"
if [[ "$PROJ" == hermes ]]; then
  if [[ ! "$TAG" =~ ^v[0-9]+(\.[0-9]+){2,}$ ]]; then
    echo "Hermes target must be a stable numeric v-tag like v0.21.7 or v2026.9.24: $TAG" >&2
    exit 1
  fi
  pin_file="patches/buzz/Dockerfile"
  [ -f "$pin_file" ] || { echo "missing frontdoor Dockerfile: $pin_file" >&2; exit 1; }
  hermes_stamp_file="patches/hermes/Dockerfile"
  [ -f "$hermes_stamp_file" ] || { echo "missing hermes Dockerfile: $hermes_stamp_file" >&2; exit 1; }
  old_pin="$(sed -n -E 's/.*git clone --depth 1 --branch (v[0-9]+(\.[0-9]+){2,})[[:space:]].*/\1/p' "$pin_file")"
  pin_count="$(printf '%s\n' "$old_pin" | sed '/^$/d' | wc -l)"
  [ "$pin_count" = 1 ] || {
    echo "expected exactly one frontdoor Hermes tag in $pin_file; found $pin_count" >&2
    exit 1
  }
fi

echo "── checkout $PROJ: $OLD → $TAG ──"
# Drop stale patched files so a new version's checkout never collides with them.
find "$UP" -type d -name opc -prune -exec rm -rf {} +
git -C "$UP" checkout "$TAG"
if [[ "$PROJ" == hermes ]]; then
  # The clone tag plus the three places the frontdoor stamps the version
  # (install stamp --base-version/--display-version, image-provenance
  # "version"); the number is the tag without its leading v. Idempotent, so it
  # also repairs a version left behind by a hand-edited clone line.
  pin_ver="${TAG#v}"
  sed -E -i \
    -e "s|(git clone --depth 1 --branch )v[0-9.]+|\1${TAG}|" \
    -e "s|(--base-version )[0-9][0-9.]*|\1${pin_ver}|" \
    -e "s|(--display-version )[0-9][0-9.]*|\1${pin_ver}|" \
    -e "s|(\"image\":\"opc/frontdoor\",\"version\":\")[0-9][0-9.]*|\1${pin_ver}|" \
    "$pin_file"
  if [[ "$old_pin" != "$TAG" ]]; then
    echo "aligned frontdoor Hermes pin: $old_pin → $TAG"
  fi
  echo "frontdoor Hermes version stamps: $pin_ver"
  # The hermes image builds from upstream/hermes itself (no clone line), but
  # stamps the same three versions; its commit comes from HERMES_GIT_SHA below.
  sed -E -i \
    -e "s|(--base-version )[0-9][0-9.]*|\1${pin_ver}|" \
    -e "s|(--display-version )[0-9][0-9.]*|\1${pin_ver}|" \
    -e "s|(\"image\":\"opc/hermes\",\"version\":\")[0-9][0-9.]*|\1${pin_ver}|" \
    "$hermes_stamp_file"
  echo "hermes Hermes version stamps: $pin_ver"
fi
git add "$UP"
echo "── re-apply patches ──"
scripts/prepare.sh
BUILD_SERVICES_FOR_PROJ="${BUILD_SERVICES[$PROJ]:-${SERVICES[$PROJ]}}"
echo "── rebuild + redeploy ${SERVICES[$PROJ]} ──"
BUILD_ARGS=()
case "$PROJ" in
  paperclip)
    BUILD_ARGS=(--build-arg "PAPERCLIP_BUILD_VERSION=$TAG"
      --build-arg "PAPERCLIP_BUILD_COMMIT=$(git -C "$UP" rev-parse HEAD)")
    ;;
  hermes)
    BUILD_ARGS=(--build-arg "HERMES_GIT_SHA=$(git -C "$UP" rev-parse HEAD)")
    ;;
esac
docker compose build $BUILD_SERVICES_FOR_PROJ "${BUILD_ARGS[@]}"
docker compose up -d --force-recreate ${SERVICES[$PROJ]}

echo "── verify: migrations advanced ──"
if ! tests/migrations.sh "$PROJ"; then
  echo
  echo "MIGRATION GATE FAILED for $PROJ → $TAG."
  echo "The stack may look healthy — that is the failure mode, not evidence"
  echo "against it. Restore the volume backup before deciding anything else."
  exit 1
fi

echo "── done: $PROJ → $TAG ──"
echo "next: tests/connectivity.sh (and the component's own live gate)"
