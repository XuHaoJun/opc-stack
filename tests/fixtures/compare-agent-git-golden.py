#!/usr/bin/env python3
"""Compare an agent git config listing against tests/fixtures/frontdoor-agent-git-golden.json.

    compare-agent-git-golden.py <golden.json> <list-file> <include-path> <pubkey> <relay> <host> <keydir>

<list-file> is `git config --file <agent config> --list` output. The first entry must be
`include.path=<include-path>` (the existing global, gh credentials, included FIRST so the agent
entries that follow win); the rest must match the golden's `git_config` sequence after the
placeholders are filled in. Keys listed in `compare_presence_only` only need a non-empty value.

Shared by tests/frontdoor-units.sh (offline, generated key) and tests/webapp.sh (the running
frontdoor's gateway). Exit 0 on a match, otherwise exits with the first difference.
"""
import json
import sys


def split(key):
    # git's key equality: section and variable ignore case, the subsection does not.
    section, rest = key.split(".", 1)
    sub, _, var = rest.rpartition(".")
    return (section.lower(), sub, var.lower())


def main():
    golden_path, list_path, include, pub, relay, host, keydir = sys.argv[1:]
    golden = json.load(open(golden_path))
    subst = {"<KEYDIR>": keydir, "<PUBKEY>": pub, "<RELAY>": relay, "<HOST>": host}

    def fill(s):
        for k, v in subst.items():
            s = s.replace(k, v)
        return s

    got = []
    for line in open(list_path, encoding="utf-8").read().splitlines():
        k, _, v = line.partition("=")
        got.append((k, v))
    if not got or got[0] != ("include.path", include):
        sys.exit(f"first entry must include the existing global {include!r}, got {got[:1]}")
    got = got[1:]
    want = [(fill(k), fill(v)) for k, v in golden["git_config"]]
    presence = {split(k) for k in golden.get("compare_presence_only", [])}
    if [split(k) for k, _ in got] != [split(k) for k, _ in want]:
        sys.exit(f"key sequence differs:\n got  {[k for k, _ in got]}\n want {[k for k, _ in want]}")
    for (gk, gv), (wk, wv) in zip(got, want):
        if split(wk) in presence:
            if not gv:
                sys.exit(f"{wk} is empty")
            continue
        if gv != wv:
            sys.exit(f"{wk}: got {gv!r}, want {wv!r}")


main()
