# shellcheck shell=bash
# Tag-family rules shared by scripts/outdated.sh, scripts/upgrade-preflight.sh
# and scripts/upgrade.sh. Sourced, never executed.
#
# One rule in one place: which tag at a submodule's HEAD is "the pin". Upstream
# keeps prerelease aliases on a stable release commit (Hermes: rc.3-v1.0.0 and
# waived-rc.3-v1.0.0-1 beside v1.0.0; Paperclip: beta/v2026.1203.0-beta.0
# beside v2026.1207.0). `git tag --points-at HEAD` lists them alphabetically,
# so `| head -1` names the alias, and every report built on it reads like a
# prerelease pin. `git describe` is worse: it can name another tag family
# entirely (buzz → mobile-v…, paperclip → @paperclipai/adapter-…).

# Split a tag into "<prefix>\t<version>", dropping one trailing pre-release
# segment first so a pre-release pin still names the family it belongs to.
# The prefix is everything up to the trailing run of [0-9.] — anchoring on the
# last non-numeric character is what keeps `desktop-v` and `@scope/pkg@` whole.
opc_split_tag() {
  local tag="$1" core ver prefix
  core="$tag"
  if [[ "$core" =~ ^(.+[0-9])-[A-Za-z][A-Za-z0-9]*(\.[0-9]+)?$ ]]; then
    core="${BASH_REMATCH[1]}"
  fi
  ver="${core##*[!0-9.]}"
  prefix="${core%"$ver"}"
  [[ "$ver" =~ ^[0-9]+(\.[0-9]+)+$ ]] || return 1
  printf '%s\t%s\n' "$prefix" "$ver"
}

# A tag is stable when it carries no pre-release suffix AND no pre-release
# marker in its prefix (rc.3-v1.0.0 ends in a clean version, but its prefix
# says what it is).
opc_tag_is_stable() {
  local split prefix ver
  split="$(opc_split_tag "$1")" || return 1
  prefix="${split%%$'\t'*}"
  ver="${split##*$'\t'}"
  [ "$1" = "$prefix$ver" ] || return 1
  [[ ! "${prefix,,}" =~ (^|[./_-])(alpha|beta|rc|canary|nightly|preview)([./_-]|$) ]]
}

# The pin of a checkout: the first stable tag at HEAD, else the first tag at
# HEAD, else nothing (caller decides the fallback).
opc_head_pin_tag() {
  local dir="$1" tag first=""
  while IFS= read -r tag; do
    [ -n "$tag" ] || continue
    [ -n "$first" ] || first="$tag"
    if opc_tag_is_stable "$tag"; then
      printf '%s\n' "$tag"
      return 0
    fi
  done < <(git -C "$dir" tag --points-at HEAD 2>/dev/null)
  [ -z "$first" ] || printf '%s\n' "$first"
}
