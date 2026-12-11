#!/usr/bin/env bash
# Read-only pre-flight for an upstream tag bump.
#   scripts/upgrade-preflight.sh <buzz|hermes|paperclip|tencentdb> <tag>
#
# Every mechanical probe the upgrade needs, run by a machine instead of
# remembered by whoever is doing the upgrade. That distinction is the whole
# point: the one check that would have caught the tencentdb v2.0.1 overlay
# clobber existed only as a line in a checklist document, and a line in a
# document is not a check.
#
# Touches nothing: no checkout, no ref update, no container, no volume. The
# only network use is `git fetch --tags` on the submodule, plus — when the
# submodule is a shallow clone — one fetch that deepens its object store to the
# old tag, so the commit count is real (it writes no ref, only objects and
# .git/shallow).
#
# Exit codes (the skill and scripts/upgrade.sh both branch on these):
#   0  nothing needs a human decision — the upgrade is mechanical
#   1  findings that need a human decision before proceeding
#   2  cannot report (unknown component, missing submodule, tag not on origin)
set -uo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=scripts/tag-family.sh
. scripts/tag-family.sh

PROJ="${1:-}"
TAG="${2:-}"
if [ -z "$PROJ" ] || [ -z "$TAG" ]; then
  echo "usage: scripts/upgrade-preflight.sh <buzz|hermes|paperclip|tencentdb> <tag>" >&2
  exit 2
fi

# Component → submodule directory. tencentdb's submodule is NOT named after
# the component; same mismatch prepare.sh and upgrade.sh already handle.
declare -A SUBMODULE=(
  [buzz]=buzz
  [hermes]=hermes
  [paperclip]=paperclip
  [tencentdb]=tencentdb-agent-memory
)
# Build inputs each patched Dockerfile consumes. Drift here means the patch
# itself may need edits before the rebuild — see references/risk-checklist.md §3.
declare -A PATCH_INPUTS=(
  [buzz]="Cargo.toml crates web admin-web package.json pnpm-lock.yaml pnpm-workspace.yaml patches migrations"
  [hermes]="pyproject.toml uv.lock package.json web ui-tui apps/shared plugins docker scripts"
  [paperclip]="package.json pnpm-lock.yaml pnpm-workspace.yaml patches scripts/docker-entrypoint.sh server ui packages/db docker/tailscale.LICENSE packages/paperclip-runner/acpx-profiles.json packages/paperclip-runner/antigravity-distributions.json"
  [tencentdb]="MemoryCore MemoryProxy MemoryPanel MemoryKnowledge deploy/panel-knowledge-combined"
)
# The upstream files our patched Dockerfiles/entrypoints were ADAPTED FROM.
# Higher signal than the input list above: a change here means our copy may be
# stale in a way rsync cannot tell us about, because patches/ overwrites rather
# than merges. This is the same shape as the whole-file schema overlay that
# silently reverted upstream's additions — just at Dockerfile level.
declare -A ADAPTED_FROM=(
  [buzz]="Dockerfile"
  [hermes]="Dockerfile docker/stage2-hook.sh docker/entrypoint-dispatch.sh"
  [paperclip]="Dockerfile scripts/docker-entrypoint.sh"
  [tencentdb]="MemoryCore/Dockerfile MemoryProxy/Dockerfile deploy/panel-knowledge-combined/Dockerfile deploy/panel-knowledge-combined/start-combined.sh"
)

if [ -z "${SUBMODULE[$PROJ]:-}" ]; then
  echo "unknown component '$PROJ' (pick from: ${!SUBMODULE[*]})" >&2
  exit 2
fi
UP="upstream/${SUBMODULE[$PROJ]}"
[ -d "$UP/.git" ] || [ -f "$UP/.git" ] || {
  echo "missing submodule $UP — run 'git submodule update --init' first" >&2
  exit 2
}

FINDINGS=0
finding() { FINDINGS=$((FINDINGS + 1)); printf '  ! %s\n' "$1"; }
note()    { printf '    %s\n' "$1"; }
section() { printf '\n── %s ──\n' "$1"; }

git -C "$UP" fetch origin --tags --prune --quiet 2>/dev/null || \
  note "warning: fetch failed; probes run against the local object store only"

if ! git -C "$UP" rev-parse -q --verify "refs/tags/$TAG^{commit}" >/dev/null 2>&1; then
  echo "tag '$TAG' not found in $UP (after fetch)" >&2
  exit 2
fi

# The pin is what a tag POINTS AT, not what `git describe` invents: describe
# reports buzz as `mobile-v0.11.0-rc.2-22-g…`, which is not a tag anybody set.
# Among the tags at HEAD the stable one wins over prerelease aliases of the
# same commit (scripts/tag-family.sh).
OLD="$(opc_head_pin_tag "$UP")"
[ -n "$OLD" ] || OLD="$(git -C "$UP" rev-parse --short HEAD)"

printf '── upgrade preflight: %s %s → %s ──\n' "$PROJ" "$OLD" "$TAG"

# ── delta ───────────────────────────────────────────────────────────────
section "delta"
# The submodules are shallow clones. Without the history between the tags,
# rev-list counts against a truncated graph and prints a plausible wrong number
# (1 for Hermes v1.0.0..v1.0.1, really 1545). Fetch exactly the commits of $TAG
# that $OLD cannot reach — what OLD..TAG means — and count only if that worked.
# (--shallow-exclude cuts the graph just above $OLD, so merge-base stays empty
# afterwards; it cannot be the success test.) A "?" reads as a question; a wrong
# number reads as data.
COMMITS='?'
if [ "$(git -C "$UP" rev-parse -q --verify "$OLD^{commit}" 2>/dev/null)" = \
     "$(git -C "$UP" rev-parse -q --verify "$TAG^{commit}" 2>/dev/null)" ]; then
  COMMITS=0   # git refuses a shallow-exclude fetch that would send nothing
elif [ "$(git -C "$UP" rev-parse --is-shallow-repository 2>/dev/null)" != true ] || \
   git -C "$UP" fetch --quiet --no-tags origin --shallow-exclude="$OLD" "refs/tags/$TAG" 2>/dev/null; then
  COMMITS="$(git -C "$UP" rev-list --count "$OLD..$TAG" 2>/dev/null || echo '?')"
else
  note "warning: shallow clone and the history back to $OLD could not be fetched — commit count unknown"
fi
FILES="$(git -C "$UP" diff --name-only "$OLD..$TAG" 2>/dev/null | wc -l | tr -d ' ')"
note "$COMMITS commits, $FILES files changed"
case "$TAG" in
  *-beta*|*-rc*|*canary*|*-alpha*)
    finding "target is a PRERELEASE tag ($TAG) — default risk is high" ;;
esac

# ── changelog / release notes ───────────────────────────────────────────
section "changelog"
notes_found=0
for cand in "CHANGELOG.md" "releases/${TAG}.md" "releases/${TAG#v}.md"; do
  if git -C "$UP" cat-file -e "$TAG:$cand" 2>/dev/null; then
    note "found $cand"
    notes_found=1
    guide="$(git -C "$UP" show "$TAG:$cand" 2>/dev/null | \
      grep -A8 -iE '^#+ *(upgrade|breaking|migration|迁移|升级)' | head -30)"
    [ -n "$guide" ] && printf '%s\n' "$guide" | sed 's/^/    │ /'
  fi
done
[ "$notes_found" = 1 ] || note "no CHANGELOG.md or releases/<tag>.md at $TAG"
# A repo that documents upgrades per release and then ships a tag WITHOUT one
# has withdrawn the only assurance we rely on ("migrations run automatically,
# no manual action required"). Absence of the note is the finding, not proof
# that nothing is needed.
if git -C "$UP" ls-tree -d --name-only "$TAG" -- releases 2>/dev/null | grep -q .; then
  addednotes="$(git -C "$UP" diff --name-status "$OLD..$TAG" -- releases/ 2>/dev/null | \
    awk '$1 == "A" {print $2}')"
  if [ -n "$addednotes" ]; then
    note "release notes added in range:"
    printf '%s\n' "$addednotes" | sed 's/^/      /'
  else
    finding "upstream keeps releases/ notes but shipped NO note for $TAG — the usual \"no manual action required\" assurance is absent; read the commit log instead"
  fi
fi
# Subject grep is a HINT, never a gate: tencentdb's commit subjects are Chinese.
hits="$(git -C "$UP" log --oneline "$OLD..$TAG" 2>/dev/null | \
  grep -icE 'migrat|break|schema|config|deprecat|env |api ' || true)"
note "risk keywords in commit subjects: ${hits:-0} (hint only — subjects may not be English)"
dhits="$(git -C "$UP" diff "$OLD..$TAG" 2>/dev/null | \
  grep -icE 'ALTER TABLE|CREATE TABLE|DROP TABLE|migrat' || true)"
note "risk keywords in diff content: ${dhits:-0}"

# ── patch build inputs ──────────────────────────────────────────────────
section "patch build inputs"
changed_inputs=""
for path in ${PATCH_INPUTS[$PROJ]}; do
  if ! git -C "$UP" cat-file -e "$TAG:$path" 2>/dev/null && \
     ! git -C "$UP" ls-tree -d --name-only "$TAG" -- "$path" 2>/dev/null | grep -q .; then
    finding "build input GONE at $TAG: $path — the patched Dockerfile references it"
    continue
  fi
  if git -C "$UP" diff --quiet "$OLD..$TAG" -- "$path" 2>/dev/null; then :; else
    changed_inputs="$changed_inputs $path"
  fi
done
if [ -n "$changed_inputs" ]; then
  note "changed (review the patch against these):$changed_inputs"
else
  note "no patched build input changed"
fi

for src in ${ADAPTED_FROM[$PROJ]}; do
  if ! git -C "$UP" cat-file -e "$TAG:$src" 2>/dev/null; then
    finding "adapted-from source GONE at $TAG: $src — our patches/ copy has no upstream counterpart any more"
  elif git -C "$UP" diff --quiet "$OLD..$TAG" -- "$src" 2>/dev/null; then :; else
    finding "adapted-from source CHANGED at $TAG: $src — diff it against our copy in patches/ before rebuilding"
    note "      git -C $UP diff $OLD..$TAG -- $src"
  fi
done

# ── patch probe ─────────────────────────────────────────────────────────
# probe_patch_chain "<label>|<patch>|<consequence>" ...
# Applies the patches IN ORDER, with --fuzz=0, to the target tag's copy of the
# files they edit — the same sequence the Dockerfile runs, so a hunk that sits
# on a line an earlier patch added is judged the way the build judges it. The
# file list comes from the patches' own `--- a/` headers: a hard-coded list once
# left out one file, and the probe reported a clean patch as broken. A patch
# that fails is not applied, so the next one is judged against the tree the
# build would never reach — still worth reporting, and reported separately.
probe_patch_chain() {
  local spec label pf pf_abs conseq tmp targets missing t
  tmp="$(mktemp -d)"
  for spec in "$@"; do
    IFS='|' read -r label pf conseq <<<"$spec"
    if [ ! -f "$pf" ]; then
      finding "overlay patch missing: $pf"
      continue
    fi
    pf_abs="$PWD/$pf"
    targets="$(sed -n -E 's|^--- a/([^[:space:]]+).*|\1|p' "$pf" | sort -u)"
    missing=""
    for t in $targets; do
      if ! git -C "$UP" cat-file -e "$TAG:$t" 2>/dev/null; then
        missing="$missing $t"
      elif [ ! -e "$tmp/$t" ]; then
        mkdir -p "$tmp/$(dirname "$t")"
        git -C "$UP" show "$TAG:$t" > "$tmp/$t"
      fi
    done
    if [ -n "$missing" ]; then
      finding "$label target GONE at $TAG:$missing — the patch has no target any more"
      continue
    fi
    if (cd "$tmp" && patch -p1 --fuzz=0 --dry-run --force < "$pf_abs" >/dev/null 2>&1); then
      (cd "$tmp" && patch -p1 --fuzz=0 --force --no-backup-if-mismatch < "$pf_abs" >/dev/null 2>&1)
      note "$label applies cleanly at $TAG"
    else
      finding "$label does NOT apply at $TAG — $conseq"
    fi
  done
  rm -rf "$tmp"
}

# ── per-component probes ────────────────────────────────────────────────
section "component probes"
case "$PROJ" in

buzz)
  # sqlx embeds migrations at compile time and refuses to start when a
  # previously-applied migration is missing or its checksum moved. So the
  # only safe shape for a bump is "new files only".
  edited="$(git -C "$UP" diff --name-status "$OLD..$TAG" -- migrations/ 2>/dev/null | \
    awk '$1 != "A" {print $2}')"
  added="$(git -C "$UP" diff --name-status "$OLD..$TAG" -- migrations/ 2>/dev/null | \
    awk '$1 == "A"' | wc -l | tr -d ' ')"
  note "migrations added: $added"
  if [ -n "$edited" ]; then
    finding "existing migration files were MODIFIED — sqlx will hard-fail with VersionMismatch:"
    printf '%s\n' "$edited" | sed 's/^/      /'
  fi
  nt="$(git -C "$UP" diff "$OLD..$TAG" -- migrations/ 2>/dev/null | \
    grep -c '^+.*no-transaction' || true)"
  if [ "${nt:-0}" != 0 ]; then
    finding "new '-- no-transaction' migration(s): a mid-way failure leaves _sqlx_migrations dirty and needs manual repair"
  fi
  note "auto-apply: BUZZ_AUTO_MIGRATE is hard-coded true in docker-compose.yml (not .env-overridable)"
  # Memory-ingress metadata patch: the buzz image applies
  # patches/buzz/patches/opc-memory-ingress-meta.patch with --fuzz=0 in the builder
  # stage, so any drift in these anchors stops the build. Each failure is a finding.
  for anchor in "pub fn format_prompt(" "session_prompt_blocks_with_idle_timeout" "fn build_prompt_params("; do
    if ! git -C "$UP" grep -q -F "$anchor" "$TAG" -- crates/buzz-acp/src 2>/dev/null; then
      finding "buzz-acp anchor GONE at $TAG: $anchor — the memory-ingress patch must be regenerated"
    fi
  done
  # The builder stage applies these four, in this order, with --fuzz=0
  # (patches/buzz/Dockerfile). tests/upgrade-preflight.sh fails if this list and
  # the Dockerfile's drift apart.
  probe_patch_chain \
    "memory-ingress metadata patch|patches/buzz/patches/opc-memory-ingress-meta.patch|regenerate it, or the buzz build stops" \
    "event tag CLI patch|patches/buzz/patches/opc-event-tag-cli.patch|regenerate it, or the buzz build stops" \
    "event gate patch|patches/buzz/patches/opc-event-gate.patch|regenerate it, or the buzz build stops" \
    "self-delete tombstone patch|patches/buzz/patches/opc-self-delete-tombstone.patch|regenerate it, or the buzz build stops"

  # Silo/mc pins. opc runs Buzz upstream's pinned pgsty/silo + pgsty/mc (buzz-minio,
  # buzz-minio-init, devenv-s3, paperclip's minio-client stage). Read the TARGET tag
  # with `git show` — no checkout — and compare. Policy: opc must be equal to or
  # newer than upstream (lexical compare of the RELEASE.<ts> tag).
  silo_re='pgsty/silo:RELEASE\.[0-9TZ-]+@sha256:[0-9a-f]{64}'
  mc_re='pgsty/mc:RELEASE\.[0-9TZ-]+@sha256:[0-9a-f]{64}'
  canon_path="deploy/compose/compose.yml"
  s3_paths="$canon_path docker-compose.yml docker-compose.harness.yml deploy/charts/buzz/values.yaml"
  s3_tag() { printf '%s' "$1" | sed -E 's/.*:(RELEASE\.[0-9TZ-]+)@.*/\1/'; }
  s3_ok=1
  silo_t=""; mc_t=""; canon_txt=""
  for path in $s3_paths; do
    if ! txt="$(git -C "$UP" show "$TAG:$path" 2>/dev/null)"; then
      finding "Silo/mc pin source MISSING at $TAG: $path — cannot compare the pin"
      s3_ok=0
      continue
    fi
    [ "$path" = "$canon_path" ] && canon_txt="$txt"
    sp="$(printf '%s\n' "$txt" | grep -oE "$silo_re" | sort -u | tr '\n' ' ')"
    mp="$(printf '%s\n' "$txt" | grep -oE "$mc_re" | sort -u | tr '\n' ' ')"
    if [ -z "$silo_t" ] && [ -z "$mc_t" ] && [ "$path" = "$canon_path" ]; then
      silo_t="$sp"; mc_t="$mp"
    elif [ "$path" != "$canon_path" ] && { [ "$sp" != "$silo_t" ] || [ "$mp" != "$mc_t" ]; }; then
      [ -n "${silo_t% }" ] && [ -n "${mc_t% }" ] && {
        finding "Buzz upstream copies disagree on the Silo/mc pin at $TAG: $path has silo=[${sp% }] mc=[${mp% }], $canon_path has silo=[${silo_t% }] mc=[${mc_t% }]"
        s3_ok=0
      }
    fi
  done
  if [ -n "$canon_txt" ] && [ -z "${silo_t% }" ]; then
    finding "Buzz upstream left Silo at $TAG: $canon_path no longer pins pgsty/silo — devenv-s3 stays on Silo under opc's own pin; re-decide whether buzz-minio should follow upstream"
    printf '%s\n' "$canon_txt" | grep -E 'image:' | sed 's/^/      /'
    s3_ok=0
  fi
  if [ -n "${silo_t% }" ] && [ -z "${mc_t% }" ]; then
    finding "Buzz upstream canonical $canon_path no longer pins pgsty/mc at $TAG (silo pin present) — the client pin cannot be compared"
    s3_ok=0
  fi
  # opc's own pins, comment lines stripped. Expected: 2 silo + 1 mc in
  # docker-compose.yml (buzz-minio, devenv-s3, buzz-minio-init) and 1 mc in the
  # paperclip Dockerfile. A copy that is not fully pinned (:latest, no digest)
  # would otherwise silently drop out of the comparison.
  opc_strip() { [ -f "$1" ] && grep -vE '^[[:space:]]*#' "$1" || true; }
  opc_silo="$(opc_strip docker-compose.yml | grep -oE "$silo_re" | sort -u)"
  n_silo="$(opc_strip docker-compose.yml | grep -oE "$silo_re" | wc -l | tr -d ' ')"
  n_mc_c="$(opc_strip docker-compose.yml | grep -oE "$mc_re" | wc -l | tr -d ' ')"
  n_mc_d="$(opc_strip patches/paperclip/Dockerfile | grep -oE "$mc_re" | wc -l | tr -d ' ')"
  opc_mc="$( { opc_strip docker-compose.yml; opc_strip patches/paperclip/Dockerfile; } | grep -oE "$mc_re" | sort -u)"
  if [ "$n_silo" != 2 ] || [ "$n_mc_c" != 1 ] || [ "$n_mc_d" != 1 ]; then
    finding "opc Silo/mc pins incomplete: found silo=$n_silo (want 2: buzz-minio, devenv-s3), mc in docker-compose.yml=$n_mc_c (want 1), mc in patches/paperclip/Dockerfile=$n_mc_d (want 1) — a copy is unpinned or reformatted"
  fi
  if [ "$(printf '%s\n' "$opc_silo" | grep -c .)" -gt 1 ] || [ "$(printf '%s\n' "$opc_mc" | grep -c .)" -gt 1 ]; then
    finding "opc Silo/mc pins disagree among themselves: silo=[$(echo $opc_silo)] mc=[$(echo $opc_mc)]"
  fi
  if [ "$s3_ok" = 1 ] && [ -n "${silo_t% }" ] && [ -n "${mc_t% }" ]; then
    drift=""
    for want in $silo_t $mc_t; do
      case "$want" in pgsty/silo:*) have="$opc_silo" ;; *) have="$opc_mc" ;; esac
      [ -z "$have" ] && { drift="$drift
      ${want%%:*}: opc has no pin, upstream $want"; continue; }
      for h in $have; do
        if [ "$h" != "$want" ] && ! [ "$(s3_tag "$h")" \> "$(s3_tag "$want")" ]; then
          drift="$drift
      opc $h -> upstream $want"
        fi
      done
    done
    if [ -n "$drift" ]; then
      finding "Silo/mc pin drift: opc is older than Buzz upstream at $TAG:$drift"
      note "      after OPC_UPGRADE_ACK_FINDINGS=1 scripts/upgrade.sh buzz $TAG (this finding is expected; ACK it):"
      note "      1. back up the buzz-miniodata volume"
      note "      2. bump the pins in docker-compose.yml (buzz-minio, buzz-minio-init, devenv-s3) and patches/paperclip/Dockerfile"
      note "      3. docker compose up -d --force-recreate buzz-minio buzz-minio-init devenv-s3"
      note "      4. scripts/prepare.sh && docker compose up -d --build paperclip, then docker compose up -d (paperclip builds from prepare.sh's copy; the last up resumes what the backup stopped)"
      note "      5. run tests/s3-pins.sh --pull, tests/devenv-s3.sh, and a Buzz media upload/download check"
      note "      6. read the mc release notes; from 20261112 onward policy JSON is decoded strictly"
    else
      note "Silo/mc pins: opc equal to or newer than Buzz upstream at $TAG"
    fi
  fi
  ;;

paperclip)
  # Probe all overlays the Dockerfile applies, independently of SQL changes.
  tmp="$(mktemp -d)"
  if git -C "$UP" archive "$TAG" | tar -x -C "$tmp"; then
    for overlay in omp-acpx-runtime-env task-bound-runtime-mcp acpx-terminal-env acpx-terminal-projection custom-acp-command-probe harness-health-verification unassigned-comment-wake disable-public-assistant-mcp; do
      pf="patches/paperclip/patches/$overlay.patch"
      if [ ! -f "$pf" ]; then
        finding "overlay patch missing: $pf"
        continue
      fi
      pf_abs="$PWD/$pf"
      if (cd "$tmp" && patch -p1 --fuzz=0 --dry-run --force < "$pf_abs" >/dev/null 2>&1); then
        note "$overlay overlay patch applies cleanly at $TAG"
      else
        finding "$overlay overlay patch does NOT apply at $TAG — regenerate it, or the build stops"
      fi
    done
  else
    finding "cannot archive $TAG to probe Paperclip build overlays"
  fi
  rm -rf "$tmp"
  # Count .sql only. The directory also holds drizzle's meta/ snapshots, so an
  # unfiltered count reads high (18 "added" for 11 actual migrations) and the
  # number is used for judgement.
  added="$(git -C "$UP" diff --name-status "$OLD..$TAG" -- packages/db/src/migrations/ 2>/dev/null | \
    awk '$1 == "A" && $2 ~ /\.sql$/' | wc -l | tr -d ' ')"
  note "migrations added: $added (applied automatically on boot — the container is non-TTY)"
  # A modified .sql that has already been applied cannot be re-applied: drizzle
  # keys the journal by hash, so the change reaches no existing database and the
  # schema silently diverges between a fresh install and this one.
  pcedited="$(git -C "$UP" diff --name-status "$OLD..$TAG" -- packages/db/src/migrations/ 2>/dev/null | \
    awk '$1 != "A" && $2 ~ /\.sql$/ {print $2}')"
  if [ -n "$pcedited" ]; then
    finding "existing migration .sql files were MODIFIED — already-applied databases will never see the change:"
    printf '%s\n' "$pcedited" | sed 's/^/      /'
  fi
  drops="$(git -C "$UP" diff "$OLD..$TAG" -- packages/db/src/migrations/ 2>/dev/null | \
    grep -ciE '^\+.*(DROP TABLE|DROP COLUMN)' || true)"
  if [ "${drops:-0}" != 0 ]; then
    finding "destructive migration(s) ($drops DROP statements) — downgrade becomes impossible without the volume backup"
  fi
  ;;

hermes)
  newver="$(git -C "$UP" show "$TAG:hermes_cli/config_defaults.py" 2>/dev/null | \
    sed -n 's/.*"_config_version": *\([0-9]\+\).*/\1/p' | head -1)"
  ourver="$(sed -n 's/^OPC_CONFIG_VERSION=\([0-9]\+\).*/\1/p' \
    patches/hermes/hermes-entrypoint.sh 2>/dev/null | head -1)"
  note "seeded literal: ${ourver:-?} · upstream default at $TAG: ${newver:-?}"
  if [ -n "$newver" ] && [ -n "$ourver" ] && [ "$newver" != "$ourver" ]; then
    finding "_config_version drift — read these ladder steps, then bump the literal in BOTH entrypoints:"
    git -C "$UP" show "$TAG:hermes_cli/config_migrations.py" 2>/dev/null | \
      sed -n 's/^def \(_migrate_to_[0-9]\+\).*/\1/p' | \
      awk -v a="$ourver" '{ n = $0; sub(/_migrate_to_/, "", n); if (n + 0 > a + 0) print "      " $0 }'
  fi
  # tests/scientist.sh imports these PRIVATE functions and hermes-entrypoint.sh
  # mirrors their logic in shell. A rename breaks the gate in a way that reads
  # like a scientist-lane regression rather than an upgrade artifact.
  for fn in _read_container_argv _is_dashboard_container _strip_container_argv_prefix; do
    if ! git -C "$UP" show "$TAG:hermes_cli/container_boot.py" 2>/dev/null | grep -q "def $fn"; then
      finding "hermes_cli.container_boot.$fn is GONE at $TAG — tests/scientist.sh imports it and hermes-entrypoint.sh mirrors it"
    fi
  done
  if git -C "$UP" diff --quiet "$OLD..$TAG" -- hermes_cli/container_boot.py 2>/dev/null; then :; else
    finding "container_boot.py changed — re-read the two argv helpers and re-sync opc_is_dashboard_container in patches/hermes/hermes-entrypoint.sh"
  fi
  # ACP sidecar patch (memory ingress): the buzz frontdoor image applies
  # patches/buzz/patches/hermes-acp-memory-ingress.patch with --fuzz=0, so any
  # drift in these anchors stops the build. Each failure is a finding, not a warning.
  if ! git -C "$UP" show "$TAG:acp_adapter/gateway_server.py" 2>/dev/null | grep 'class GatewayACPAgent' >/dev/null; then
    finding "native acp_adapter.gateway_server.GatewayACPAgent is gone at $TAG — regenerate the active sidecar patch"
  fi
  if ! git -C "$UP" show "$TAG:acp_adapter/content.py" 2>/dev/null | grep -q '"\\n".join(text_parts)'; then
    finding "acp_adapter/content.py no longer joins with \"\\\\n\".join(text_parts) at $TAG — the sidecar patch's hunk context moved, regenerate it"
  fi
  # Decision D3: upstream retires the standalone dashboard into the Webapp. The
  # public tracker (#160209) closed on 2026-12-10 with D3 moved to upstream's
  # private Linear, so the only public trace is this gate: it sends HERMES CLOUD
  # dashboards to their Webapp and returns None everywhere else. If it widens or
  # disappears, re-decide hermes-dashboard and invariant 8's dashboard exception
  # (docs/agents/hermes-runtime.md, "dashboard：觀察者, 待淘汰").
  d3_fn() { git -C "$UP" show "$1:hermes_cli/web_routers/status.py" 2>/dev/null | \
    awk '/^def _hosted_webapp_move\(/ {on=1; print; next} on && /^(def|class) / {exit} on {print}'; }
  d3_old="$(d3_fn "$OLD")"; d3_new="$(d3_fn "$TAG")"
  if [ -z "$d3_new" ]; then
    finding "dashboard→Webapp move gate (_hosted_webapp_move) is GONE at $TAG — D3 may have landed; re-decide the standalone hermes-dashboard"
  elif [ "$d3_old" != "$d3_new" ]; then
    finding "dashboard→Webapp move gate CHANGED at $TAG — read it: if it reaches self-hosted dashboards, D3 landed; re-decide the standalone hermes-dashboard"
    note "      git -C $UP diff $OLD..$TAG -- hermes_cli/web_routers/status.py"
  else
    note "dashboard→Webapp move gate unchanged (D3 still Cloud-only)"
  fi
  # Both image builds apply these two, in this order, with --fuzz=0
  # (patches/hermes/Dockerfile and patches/buzz/Dockerfile; tests/upgrade-preflight.sh
  # holds this list to both).
  probe_patch_chain \
    "ACP sidecar patch|patches/buzz/patches/hermes-acp-memory-ingress.patch|regenerate it, or the frontdoor build stops" \
    "gateway guards patch|patches/buzz/patches/hermes-opc-gateway-guards.patch|dashboard observer/attach-only would break"
  ;;

tencentdb)
  # The overlay is a patch precisely so this probe can exist.
  pf="patches/tencentdb-agent-memory/MemoryCore/patches/v3-meta-schemas.patch"
  target="MemoryCore/src/metadata/router/v3-meta-schemas.ts"
  if [ -f "$pf" ]; then
    pf_abs="$PWD/$pf"
    tmp="$(mktemp -d)"
    mkdir -p "$tmp/src/metadata/router"
    if git -C "$UP" show "$TAG:$target" > "$tmp/src/metadata/router/v3-meta-schemas.ts" 2>/dev/null; then
      if (cd "$tmp" && patch -p1 --fuzz=0 --dry-run --force < "$pf_abs" >/dev/null 2>&1); then
        note "v3-meta-schemas overlay patch applies cleanly at $TAG"
      else
        finding "v3-meta-schemas overlay patch does NOT apply at $TAG — regenerate it, or the build stops"
      fi
    else
      finding "$target is gone at $TAG — the overlay has no target any more"
    fi
    rm -rf "$tmp"
  else
    finding "overlay patch missing: $pf"
  fi
  # Every image also applies an independent session-header overlay. A clean
  # schema patch alone cannot clear the Core, Proxy, or Knowledge builds.
  for context in MemoryCore MemoryProxy MemoryKnowledge; do
    if [ "$context" = MemoryKnowledge ]; then
      pf="patches/tencentdb-agent-memory/patches/knowledge-opencode-session-headers.patch"
    else
      pf="patches/tencentdb-agent-memory/$context/patches/opencode-session-headers.patch"
    fi
    if [ ! -f "$pf" ]; then
      finding "overlay patch missing: $pf"
      continue
    fi
    pf_abs="$PWD/$pf"
    tmp="$(mktemp -d)"
    if git -C "$UP" archive "$TAG" "$context" 2>/dev/null | tar -x -C "$tmp"; then
      if (cd "$tmp/$context" && patch -p1 --fuzz=0 --dry-run --force < "$pf_abs" >/dev/null 2>&1); then
        note "$context session-header overlay patch applies cleanly at $TAG"
      else
        finding "$context session-header overlay patch does NOT apply at $TAG — regenerate it, or the build stops"
      fi
    else
      finding "$context is gone at $TAG — the session-header overlay has no target"
    fi
    rm -rf "$tmp"
  done
  if ! git -C "$UP" ls-tree -d --name-only "$TAG" -- deploy/panel-knowledge-combined | grep -q .; then
    finding "deploy/panel-knowledge-combined/ gone at $TAG — the hub image is built from it (upstream MemoryKnowledge/Dockerfile is broken)"
  fi
  # Session bindings are keyed on disk. A key-format change orphans every
  # existing binding, and they live in the nottl/ bucket the sweeper skips.
  if git -C "$UP" diff --quiet "$OLD..$TAG" -- \
      MemoryProxy/src/db/binding-repo.ts MemoryProxy/src/storage/key-utils.ts 2>/dev/null; then
    note "proxy session-binding key format unchanged"
  else
    finding "proxy session-binding key format CHANGED — existing bindings orphan (clients re-run sessionInit once) and are never swept from nottl/; plan to flush proxy_kv"
  fi
  envdiff="$(git -C "$UP" diff "$OLD..$TAG" -- MemoryCore/src/gateway/config.ts 2>/dev/null | \
    grep -cE '^[-+].*TDAI_' || true)"
  note "TDAI_* env surface changes in gateway/config.ts: ${envdiff:-0}"
  note "no sqlite version stamp exists (user_version=0 on all three DBs): a wrong-version boot is undetectable — the volume backup is the only guard"
  ;;
esac

# ── verdict ─────────────────────────────────────────────────────────────
section "verdict"
if [ "$FINDINGS" = 0 ]; then
  echo "  clean — nothing found that needs a human decision"
  echo
  echo "  next: scripts/upgrade.sh $PROJ $TAG"
  exit 0
fi
echo "  $FINDINGS finding(s) need a decision before upgrading"
echo
echo "  once reviewed and accepted:"
echo "    OPC_UPGRADE_ACK_FINDINGS=1 scripts/upgrade.sh $PROJ $TAG"
exit 1
