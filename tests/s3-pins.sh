#!/usr/bin/env bash
# Offline pin gate for the S3 server/client images (Silo + mc).
#
# Proves: no minio/* image is left anywhere in compose or patches Dockerfiles;
# every OPC S3 server/client image equals Buzz upstream's pinned pgsty/silo and
# pgsty/mc (canonical: upstream/buzz/deploy/compose/compose.yml), or is newer
# with a reason comment (compose: same-line `#`; Dockerfile: a
# `# newer than upstream: <reason>` line directly above the FROM); and
# upstream's own 4 copies agree.
# "Newer" = lexical compare of the RELEASE.<timestamp> tag.
#
# --pull adds (e): both pins resolve on the registry. It runs with an EMPTY
# DOCKER_CONFIG: a locally cached image (or cached credentials) can mask a
# missing tag/digest, so a cached image cannot fail to pull. Needs network.
#
# Do not call this from scripts/prepare.sh.
set -uo pipefail
cd "$(dirname "$0")/.."

PULL=0
[[ "${1:-}" == "--pull" ]] && PULL=1

PASS=0; FAIL=0
pass() { printf 'PASS  %s\n' "$1"; PASS=$((PASS + 1)); }
fail() { printf 'FAIL  %s\n' "$1"; FAIL=$((FAIL + 1)); }

CANON=upstream/buzz/deploy/compose/compose.yml
SILO_RE='pgsty/silo:RELEASE\.[0-9TZ-]+@sha256:[0-9a-f]{64}'
MC_RE='pgsty/mc:RELEASE\.[0-9TZ-]+@sha256:[0-9a-f]{64}'
SILO_PIN="$(grep -oE "$SILO_RE" "$CANON" 2>/dev/null | sort -u)"
MC_PIN="$(grep -oE "$MC_RE" "$CANON" 2>/dev/null | sort -u)"
if [[ $(wc -l <<<"$SILO_PIN") -ne 1 || -z "$SILO_PIN" || $(wc -l <<<"$MC_PIN") -ne 1 || -z "$MC_PIN" ]]; then
  fail "canonical pins readable from $CANON"
  echo "PASS=$PASS FAIL=$FAIL"; exit 1
fi
pass "canonical pins readable from $CANON"

# Services checked against the server pin.
SERVER_SERVICES=(buzz-minio devenv-s3)
CLIENT_SERVICES=(buzz-minio-init)

tag_of() { sed -E 's/.*:(RELEASE\.[0-9TZ-]+)@.*/\1/' <<<"$1"; }

# image_line <service>: the `image:` line of a compose service in docker-compose.yml
image_line() {
  awk -v s="  $1:" '$0==s {f=1; next} f && /^  [^ #]/ {f=0} f && /^    image:/ {print; exit}' docker-compose.yml
}

# check_pin <label> <line> <canonical pin>
# Equal to canon passes. Otherwise "newer" only counts when the image has the
# canonical repo for this role, a RELEASE.<ts> tag, a sha256 digest, and a
# same-line comment giving the reason.
check_pin() {
  local label="$1" line="$2" canon="$3" img repo tag
  img="$(sed -E 's/^[[:space:]]*(image:|FROM)[[:space:]]+//' <<<"$line" | awk '{print $1}' | tr -d "\"'")"
  if [[ "$img" == "$canon" ]]; then pass "$label equals canonical pin"; return; fi
  repo="${img%%:*}"; tag="${img#*:}"; tag="${tag%%@*}"
  if [[ "$repo" != "${canon%%:*}" ]]; then
    fail "$label repo '$repo' is not '${canon%%:*}'"; return
  fi
  if ! [[ "$tag" =~ ^RELEASE\.[0-9TZ-]+$ && "$img" =~ @sha256:[0-9a-f]{64}$ ]]; then
    fail "$label is '$img': need a RELEASE.<ts> tag and @sha256 digest"; return
  fi
  if [[ "$(tag_of "$img")" > "$(tag_of "$canon")" ]]; then
    if grep -qE '#[[:space:]]*[^[:space:]]+' <<<"$line"; then
      pass "$label is newer than canonical with a reason comment"
    else
      fail "$label is newer than canonical but has no reason comment (compose: same-line #; Dockerfile: '# newer than upstream: ...' above FROM): $line"
    fi
    return
  fi
  fail "$label is '${img:-<missing>}', want $canon (or newer with a comment)"
}

# (a) no minio/ images. Three sources; compose config failing is itself a FAIL
# (without .env, ${X:?} aborts it and would otherwise leave this row vacuous).
MINIO_RE='(^|[[:space:]/="'"'"'])(quay\.io/)?minio/'
if imgs="$(docker compose config --images 2>&1)"; then
  pass "docker compose config --images succeeds"
else
  fail "docker compose config --images failed (missing .env?): $(head -c 200 <<<"$imgs")"; imgs=""
fi
bad=$(
  { printf '%s\n' "$imgs"
    grep -hE '^[[:space:]]*image:' docker-compose.yml
    find patches -name '*Dockerfile*' -type f -print0 2>/dev/null \
      | xargs -0 grep -hE '^[[:space:]]*(FROM|ARG)[[:space:]]' 2>/dev/null; } \
  | grep -E "$MINIO_RE" )
if [[ -z "$bad" ]]; then pass "no minio/ image in compose, image: lines, or patches Dockerfiles (FROM/ARG)"
else fail "minio/ image still referenced: $(tr '\n' ' ' <<<"$bad")"; fi

# (b) server pin
for s in "${SERVER_SERVICES[@]}"; do check_pin "$s image" "$(image_line "$s")" "$SILO_PIN"; done

# (c) client pin
for s in "${CLIENT_SERVICES[@]}"; do check_pin "$s image" "$(image_line "$s")" "$MC_PIN"; done
# Dockerfile: a `#` after the instruction is NOT a comment (it breaks the build),
# so the reason for a newer pin lives on the line directly above the FROM, as
# `# newer than upstream: <reason>`. The generic header comment there does not
# count, or every newer pin would pass vacuously.
DF=patches/paperclip/Dockerfile
df_from="$(grep -E '^FROM .* AS minio-client' "$DF" | sed -E 's/^FROM //')"
if [[ "$df_from" == *"#"* ]]; then
  fail "paperclip minio-client FROM has an inline '#': Docker does not treat it as a comment — put '# newer than upstream: <reason>' on the line above"
else
  df_reason="$(awk '/^FROM .* AS minio-client/ {print prev; exit} {prev=$0}' "$DF" \
    | grep -iE '^#[[:space:]]*newer than upstream:[[:space:]]*[^[:space:]]' || true)"
  check_pin "paperclip minio-client FROM" "${df_from}${df_reason:+ $df_reason}" "$MC_PIN"
fi

# (d) upstream's 4 copies agree
UP=(upstream/buzz/docker-compose.yml upstream/buzz/docker-compose.harness.yml
    upstream/buzz/deploy/compose/compose.yml upstream/buzz/deploy/charts/buzz/values.yaml)
ok=1
for f in "${UP[@]}"; do
  s="$(grep -oE "$SILO_RE" "$f" 2>/dev/null | sort -u)"
  m="$(grep -oE "$MC_RE" "$f" 2>/dev/null | sort -u)"
  if [[ "$s" != "$SILO_PIN" || "$m" != "$MC_PIN" ]]; then ok=0; echo "      $f disagrees (silo='$s' mc='$m')"; fi
done
if (( ok )); then pass "upstream's 4 copies agree on Silo and mc pins"
else fail "upstream's 4 copies agree on Silo and mc pins"; fi

# (e) registry resolves both pins, with no cached credentials
if (( PULL )); then
  cfg=""
  trap '[[ -n "$cfg" && -d "$cfg" ]] && { find "$cfg" -mindepth 1 -delete; rmdir "$cfg"; }' EXIT INT TERM
  for pin in "$SILO_PIN" "$MC_PIN"; do
    cfg="$(mktemp -d)"
    if DOCKER_CONFIG="$cfg" docker buildx imagetools inspect "$pin" >/dev/null 2>&1; then
      pass "registry resolves $pin"
    else
      fail "registry resolves $pin"
    fi
    find "$cfg" -mindepth 1 -delete; rmdir "$cfg"; cfg=""
  done
fi

echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
