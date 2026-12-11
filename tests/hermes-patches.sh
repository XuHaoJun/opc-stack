#!/bin/sh
# Offline gate for OPC's Hermes source patches. No stack; the only network use
# is docker pulling the reference image once, if it is not local yet.
#
#   tests/hermes-patches.sh [--patch <file>]... [--unit <glob>]...
#
# Applies the patches to the reference image's Hermes source with the same tool
# and flags the frontdoor build uses (GNU `patch -p1 --fuzz=0`), then runs the
# unit fixtures in tests/fixtures/hermes-unit/ with the image's interpreter
# against the patched tree. Default: every patches/buzz/patches/hermes-*.patch
# in name order and every test_*.py. `--patch` (repeatable) applies only the
# given patches, in the given order; `--unit` (repeatable) is a glob matched
# against fixture basenames. Exit 0 = all applied and all units passed, 1 = any
# failure, 2 = usage error.
#
# The reference image is upstream's own image of the Hermes the submodule pins:
# nousresearch/hermes-agent:<stable tag at upstream/hermes HEAD>, and its
# install-stamp commit must equal that HEAD. It used to be a hard-coded digest,
# which no upgrade step touched: after the v1.0.1 bump the gate stayed green by
# testing v1.0.0. OPC_HERMES_REF_IMAGE overrides the choice and the commit check
# (to try the patches on a target before upgrading); the report still names the
# Hermes version it tested.
#
# The reference image ships no `patch`, so the touched files are copied out,
# patched on the host, and copied back over /opt/hermes inside a throwaway
# container. The image's venv binds /opt/hermes through hermes-agent.pth, so the
# fixtures import the patched tree under `python -I` (no cwd/env on sys.path).
set -eu
caller=$(pwd)
cd "$(dirname "$0")/.."
repo=$(pwd)

fail() { echo "FAIL  $1"; exit 1; }
pass() { echo "ok    $1"; }
usage() { echo 'usage: tests/hermes-patches.sh [--patch <file>]... [--unit <glob>]...' >&2; exit 2; }

pin_sha=''
if [ -n "${OPC_HERMES_REF_IMAGE:-}" ]; then
  IMG=$OPC_HERMES_REF_IMAGE
else
  pin_sha=$(git -C upstream/hermes rev-parse HEAD 2>/dev/null) || \
    fail "upstream/hermes is not checked out; run 'git submodule update --init upstream/hermes' or set OPC_HERMES_REF_IMAGE"
  pin_tag=$(bash -c '. scripts/tag-family.sh && opc_head_pin_tag upstream/hermes')
  [ -n "$pin_tag" ] || \
    fail "upstream/hermes HEAD ($pin_sha) carries no tag, so there is no upstream image of it; set OPC_HERMES_REF_IMAGE"
  IMG=nousresearch/hermes-agent:$pin_tag
fi
UNIT_DIR=tests/fixtures/hermes-unit

nl='
'
patches='' units=''
while [ $# -gt 0 ]; do
  case $1 in
    --patch)
      [ $# -ge 2 ] || usage
      case $2 in /*) p=$2 ;; *) p=$caller/$2 ;; esac
      [ -f "$p" ] || fail "no such patch: $2"
      patches=$patches$p$nl; shift 2 ;;
    --unit)
      [ $# -ge 2 ] || usage
      units=$units$2$nl; shift 2 ;;
    -h|--help) usage ;;
    *) usage ;;
  esac
done
if [ -z "$patches" ]; then
  patches=$(LC_ALL=C ls patches/buzz/patches/hermes-*.patch 2>/dev/null | sed "s#^#$repo/#")$nl
  [ "$patches" != "$nl" ] || fail "no patches/buzz/patches/hermes-*.patch"
fi
[ -n "$units" ] || units="test_*.py$nl"

# Resolve unit globs against fixture basenames; a glob that matches nothing is a
# typo, not a pass.
selected=''
set -f
for pat in $units; do
  hit=''
  for f in $(LC_ALL=C ls "$UNIT_DIR" 2>/dev/null); do
    case $f in test_*.py) ;; *) continue ;; esac
    # shellcheck disable=SC2254 # $pat is the caller's glob
    case $f in $pat) hit=1
      case "$nl$selected" in *"$nl$f$nl"*) ;; *) selected=$selected$f$nl ;; esac ;;
    esac
  done
  [ -n "$hit" ] || fail "no unit fixture in $UNIT_DIR matches '$pat'"
done
set +f

command -v patch >/dev/null || fail "GNU patch is required on the host"
command -v docker >/dev/null || fail "docker is required"

# Which Hermes the image carries, from its install stamp.
# shellcheck disable=SC2016 # script runs in the container
ref=$(docker run --rm --network none --entrypoint sh "$IMG" -c \
  '/opt/hermes/.venv/bin/python -I -c "import json; d = json.load(open(\"/opt/hermes/install-stamp.json\")); print(d.get(\"commit\") or \"?\", d.get(\"displayVersion\") or \"?\")"' \
  2>/dev/null) || fail "cannot read /opt/hermes/install-stamp.json from $IMG"
ref_sha=${ref%% *}
ref_ver=${ref#* }
if [ -n "$pin_sha" ] && [ "$ref_sha" != "$pin_sha" ]; then
  fail "$IMG is Hermes $ref_ver ($ref_sha), but upstream/hermes is pinned at $pin_sha: the gate would test a different source than the build patches"
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT INT TERM
mkdir "$work/src"

# Base copy of every file any selected patch touches (absent ones are new files).
files=$(printf '%s' "$patches" | while IFS= read -r p; do
  sed -n -e 's#^+++ b/\([^[:space:]]*\).*#\1#p' -e 's#^--- a/\([^[:space:]]*\).*#\1#p' "$p"
done | LC_ALL=C sort -u)
# shellcheck disable=SC2016,SC2086 # script runs in the container; $files splits on purpose
docker run --rm --network none --entrypoint sh "$IMG" -c \
  'cd /opt/hermes && for f; do [ -e "$f" ] && printf "%s\n" "$f"; done | tar -c -T -' sh $files \
  > "$work/base.tar" || fail "could not copy Hermes source out of $IMG"
tar -x -C "$work/src" -f "$work/base.tar" || fail "unreadable source archive from $IMG"

printf '%s' "$patches" | {
  while IFS= read -r p; do
    name=${p##*/}
    if out=$(cd "$work/src" && patch -p1 --fuzz=0 --no-backup-if-mismatch --batch --forward < "$p" 2>&1); then
      pass "applies: $name"
    else
      printf '%s\n' "$out" | sed 's/^/      /'
      echo "FAIL  applies: $name"; exit 1
    fi
  done
} || exit 1

# One container for all units; each unit gets its own HERMES_HOME and a private
# bytecode cache so a stale image .pyc can never stand in for a patched source.
# shellcheck disable=SC2016,SC2086
docker run --rm --network none \
  -v "$work/src:/overlay:ro" -v "$repo/$UNIT_DIR:/units:ro" \
  --entrypoint sh "$IMG" -c '
    cp -R /overlay/. /opt/hermes/ || exit 1
    cd /tmp && rc=0
    for t; do
      if out=$(HERMES_HOME=$(mktemp -d) /opt/hermes/.venv/bin/python -I -X pycache_prefix=/tmp/pyc "/units/$t" 2>&1); then
        echo "ok    unit: $t"
      else
        printf "%s\n" "$out" | sed "s/^/      /"; echo "FAIL  unit: $t"; rc=1
      fi
    done
    exit $rc' sh $selected || exit 1

pass "hermes patches apply and units pass on $IMG (Hermes $ref_ver, $ref_sha)"
