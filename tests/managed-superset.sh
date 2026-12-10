#!/bin/sh
# Offline gate for scripts/check-managed-superset.py (called by scripts/prepare.sh).
#
#   tests/managed-superset.sh
#
# The check must give the same verdict with and without PyYAML on the host:
# setup.sh and upgrade.sh run prepare.sh before any image exists, and a host
# without python3-yaml used to fail every build (the old fallback compared
# lines, and the frontdoor file legitimately extends `platforms:`).
#   1. real files: pass with PyYAML, pass with PyYAML blocked
#   2. both parsers read the real files into the same leaves
#   3. drift (missing leaf, changed value, changed list) fails on both paths
#   4. a shape the fallback cannot read fails loudly (exit 2), never passes
set -eu
cd "$(dirname "$0")/.."

CHECK=scripts/check-managed-superset.py
SUB=patches/hermes/managed-config.yaml
SUP=patches/buzz/managed-config.yaml
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT INT TERM
mkdir "$T/noyaml"
printf 'raise ImportError("PyYAML blocked by tests/managed-superset.sh")\n' > "$T/noyaml/yaml.py"

fail() { echo "FAIL  $1"; exit 1; }
pass() { echo "ok    $1"; }

python3 -c 'import yaml' 2>/dev/null || fail "this gate needs PyYAML on the host for the reference path"
PYTHONPATH="$T/noyaml" python3 -c 'import yaml' 2>/dev/null && fail "could not block PyYAML"

# run <yaml|noyaml> <sub> <sup> → prints the exit code
run() {
  _rc=0
  if [ "$1" = noyaml ]; then
    PYTHONPATH="$T/noyaml" python3 "$CHECK" "$2" "$3" > "$T/out" 2>&1 || _rc=$?
  else
    python3 "$CHECK" "$2" "$3" > "$T/out" 2>&1 || _rc=$?
  fi
  echo "$_rc"
}

# ── 1. the real files ────────────────────────────────────────────────────────
for mode in yaml noyaml; do
  rc="$(run "$mode" "$SUB" "$SUP")"
  [ "$rc" = 0 ] || fail "real managed-config files, $mode: exit $rc: $(cat "$T/out")"
done
pass "real files: frontdoor ⊇ hermes with PyYAML and with PyYAML blocked"

# ── 2. parser parity on the real files ───────────────────────────────────────
python3 - "$CHECK" "$SUB" "$SUP" <<'PY' || fail "fallback parser reads the real files differently from PyYAML"
import importlib.util, sys, yaml
spec = importlib.util.spec_from_file_location("chk", sys.argv[1])
chk = importlib.util.module_from_spec(spec)
spec.loader.exec_module(chk)
for path in sys.argv[2:]:
    text = open(path, encoding="utf-8").read()
    want = chk.leaves(yaml.safe_load(text))
    got = chk.leaves(chk.parse_flow_document(text))
    if want != got or any(type(want[k]) is not type(got[k]) for k in want):
        sys.exit(f"{path}: yaml={want!r}\nfallback={got!r}")
PY
pass "fallback parser and PyYAML read both real files into identical leaves (values and types)"

# ── 3. drift fails on both paths ─────────────────────────────────────────────
grep -v '^platforms:' "$SUP" > "$T/missing.yaml"
sed 's/^security: {allow_lazy_installs: false}/security: {allow_lazy_installs: true}/' "$SUP" > "$T/changed.yaml"
sed 's/^agent: {disabled_toolsets: \[kanban\]}/agent: {disabled_toolsets: [kanban, cron]}/' "$SUP" > "$T/list.yaml"
grep -q 'allow_lazy_installs: true' "$T/changed.yaml" && grep -q 'kanban, cron' "$T/list.yaml" \
  || fail "drift fixtures were not produced"
for case in missing changed list; do
  for mode in yaml noyaml; do
    rc="$(run "$mode" "$SUB" "$T/$case.yaml")"
    [ "$rc" = 1 ] || fail "drift '$case', $mode: want exit 1, got $rc: $(cat "$T/out")"
  done
done
pass "drift (missing leaf, changed value, changed list) exits 1 with and without PyYAML"

# ── 4. unreadable shape without PyYAML is refused, not guessed ───────────────
{ cat "$SUP"; printf 'extra:\n  nested: true\n'; } > "$T/block.yaml"
rc="$(run noyaml "$SUB" "$T/block.yaml")"
[ "$rc" = 2 ] && grep -q 'PyYAML' "$T/out" || fail "block-style YAML without PyYAML: want exit 2 naming PyYAML, got $rc: $(cat "$T/out")"
rc="$(run yaml "$SUB" "$T/block.yaml")"
[ "$rc" = 0 ] || fail "block-style YAML with PyYAML (an unrelated extra key): want exit 0, got $rc"
pass "block-style line without PyYAML: exit 2 with an install hint (with PyYAML: read normally)"

echo "PASS  managed-superset"
