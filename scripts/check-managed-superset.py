#!/usr/bin/env python3
"""check-managed-superset.py <hermes managed-config> <frontdoor managed-config>

Exit 0 when every leaf of the first file exists in the second with the same
value, 1 when one does not (each offending leaf printed), 2 when a file cannot
be read. Called by scripts/prepare.sh; tests/managed-superset.sh drives it with
PyYAML available and blocked.

Why a leaf comparison and not "same lines": hermes-dashboard runs the hermes
image on the frontdoor home, and its save_config strips every leaf the HERMES
image manages. A leaf managed there but missing (or different) in the
frontdoor's file would be stripped from the frontdoor's config.yaml and never
enforced again: kanban back on, silently (invariant 2). The frontdoor file
legitimately extends a mapping the hermes file also names
(`platforms: {buzz: …, api_server: …}`), so a line-subset test is wrong.

PyYAML is not guaranteed on the host (setup.sh and upgrade.sh run this before
any image exists). Without it, a small parser reads the one shape these files
use: top-level `key: <flow value>` lines, where a flow value is `{…}`, `[…]`, a
double-quoted string or a plain scalar. Anything else is refused with an
"install PyYAML" message instead of being guessed at.
"""
import re
import sys


class Unsupported(Exception):
    pass


def _scalar(text):
    if text in ("true", "True", "TRUE"):
        return True
    if text in ("false", "False", "FALSE"):
        return False
    if text in ("null", "Null", "NULL", "~", ""):
        return None
    if re.fullmatch(r"[-+]?[0-9]+", text):
        return int(text)
    if re.fullmatch(r"[-+]?([0-9]+\.[0-9]*|\.[0-9]+)([eE][-+]?[0-9]+)?", text):
        return float(text)
    return text


class _Flow:
    """Recursive descent over one flow value."""

    def __init__(self, text):
        self.s, self.i = text, 0

    def ws(self):
        while self.i < len(self.s) and self.s[self.i] in " \t":
            self.i += 1

    def peek(self):
        self.ws()
        return self.s[self.i] if self.i < len(self.s) else ""

    def expect(self, ch):
        if self.peek() != ch:
            raise Unsupported(f"expected {ch!r} at column {self.i + 1}")
        self.i += 1

    def value(self):
        ch = self.peek()
        if ch == "{":
            return self.mapping()
        if ch == "[":
            return self.sequence()
        if ch == '"':
            return self.quoted()
        if ch in ("'", "&", "*", "!", "|", ">", "#", ""):
            raise Unsupported(f"unsupported token {ch!r} at column {self.i + 1}")
        return self.plain()

    def plain(self):
        start = self.i
        while self.i < len(self.s) and self.s[self.i] not in ",{}[]":
            if self.s[self.i] == ":" and self.s[self.i + 1:self.i + 2] in (" ", ""):
                break
            if self.s[self.i] == "#" and self.s[self.i - 1:self.i] in (" ", "\t"):
                raise Unsupported(f"comment inside a value at column {self.i + 1}")
            self.i += 1
        return _scalar(self.s[start:self.i].strip())

    def quoted(self):
        self.i += 1
        out = []
        escapes = {'"': '"', "\\": "\\", "n": "\n", "t": "\t", "/": "/"}
        while self.i < len(self.s):
            ch = self.s[self.i]
            if ch == '"':
                self.i += 1
                return "".join(out)
            if ch == "\\":
                nxt = self.s[self.i + 1:self.i + 2]
                if nxt not in escapes:
                    raise Unsupported(f"unsupported escape \\{nxt} at column {self.i + 1}")
                out.append(escapes[nxt])
                self.i += 2
                continue
            out.append(ch)
            self.i += 1
        raise Unsupported("unterminated string")

    def mapping(self):
        self.expect("{")
        out = {}
        if self.peek() == "}":
            self.i += 1
            return out
        while True:
            key = self.quoted() if self.peek() == '"' else self.plain()
            if not isinstance(key, (str, int, bool)) or key in out:
                raise Unsupported(f"bad or duplicate key {key!r}")
            self.expect(":")
            out[key] = self.value()
            ch = self.peek()
            self.i += 1
            if ch == "}":
                return out
            if ch != ",":
                raise Unsupported(f"expected ',' or '}}' at column {self.i}")

    def sequence(self):
        self.expect("[")
        out = []
        if self.peek() == "]":
            self.i += 1
            return out
        while True:
            out.append(self.value())
            ch = self.peek()
            self.i += 1
            if ch == "]":
                return out
            if ch != ",":
                raise Unsupported(f"expected ',' or ']' at column {self.i}")


def parse_flow_document(text):
    """The managed-config subset: comments, blank lines, top-level `key: <flow value>`."""
    doc = {}
    for number, line in enumerate(text.splitlines(), 1):
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        try:
            if line[0] in " \t":
                raise Unsupported("indented (block-style) line")
            m = re.match(r"([A-Za-z0-9_.-]+):(?:[ \t]+|$)", line)
            if not m:
                raise Unsupported("not a `key: value` line")
            key = m.group(1)
            if key in doc:
                raise Unsupported(f"duplicate top-level key {key!r}")
            flow = _Flow(line[m.end():])
            doc[key] = flow.value()
            if flow.peek():
                raise Unsupported(f"trailing text at column {m.end() + flow.i + 1}")
        except Unsupported as exc:
            raise Unsupported(f"line {number}: {exc}: {line!r}") from None
    return doc


def load(path):
    text = open(path, encoding="utf-8").read()
    try:
        import yaml
    except ImportError:
        yaml = None
    if yaml is None:
        return parse_flow_document(text)
    return yaml.safe_load(text) or {}


def leaves(doc):
    out = {}

    def walk(node, prefix):
        if isinstance(node, dict) and node:
            for key, value in node.items():
                walk(value, prefix + (str(key),))
        else:
            out[".".join(prefix)] = node

    walk(doc, ())
    return out


def main(argv):
    if len(argv) != 3:
        print("usage: check-managed-superset.py <hermes managed-config> <frontdoor managed-config>",
              file=sys.stderr)
        return 2
    try:
        sub, sup = (leaves(load(p)) for p in argv[1:])
    except Unsupported as exc:
        print(f"      cannot read the managed-config files without PyYAML ({exc}).", file=sys.stderr)
        print("      Install it (Debian/Ubuntu: apt install python3-yaml; else: pip install pyyaml)"
              " or keep both files to one flow-style `key: {…}` line per top-level key.", file=sys.stderr)
        return 2
    except OSError as exc:
        print(f"      {exc}", file=sys.stderr)
        return 2
    bad = [(k, v, sup.get(k, "<missing>")) for k, v in sub.items() if k not in sup or sup[k] != v]
    for key, want, got in bad:
        print(f"      {key}: hermes={want!r} frontdoor={got!r}")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
