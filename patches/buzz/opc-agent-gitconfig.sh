#!/bin/sh
# opc-agent-gitconfig.sh <home> <relay_url>
#
# Writes the chief of staff's agent git identity into <home>/.opc/git/ and
# prints the line `GIT_CONFIG_GLOBAL=<home>/.opc/git/config` for the caller.
#
# Why a file: before Hermes v1.0 every turn ran inside the `hermes acp` process
# buzz-acp spawned, and buzz-acp injected this identity as GIT_CONFIG_* env
# (crates/buzz-acp/src/git.rs, agent mode). From v1.0 the turn runs inside the
# resident gateway, which the frontdoor supervisor starts and buzz-acp never
# touches, so the identity must not depend on who started the process. The
# entries mirror git.rs exactly; tests/frontdoor-units.sh compares them with
# tests/fixtures/frontdoor-agent-git-golden.json so a buzz upgrade that changes
# git.rs shows up as a failing gate.
#
# Runs as HERMES_UID, never as root: started as root (the frontdoor
# entrypoint), it re-executes itself under setpriv first. Everything it touches
# is in the agent's own home (uid 10000 owns it), so a symlink the agent planted
# there — `.opc/git -> /etc/hermes` — can only lead it to files uid 10000 may
# write anyway; as root it would have chmod/chowned the target to 10000
# (managed scope gone, invariant 2) or written into /usr/local/bin. A symlinked
# `.opc` or `.opc/git` is replaced with a real directory (and said so); config
# and keyfile are written to an O_EXCL temp file and renamed over the path,
# which replaces a link instead of following it.
#
# Layout (all owned by HERMES_UID):
#   <home>/.opc/git/            0700
#   <home>/.opc/git/.nostr-key  0600  hex secret, no newline (git.rs write_keyfile_atomic)
#   <home>/.opc/git/config      0600  [include] existing global FIRST, then the
#                                     agent entries (later wins, the same
#                                     precedence the env entries had over the
#                                     global before)
#
# The existing global is $GIT_CONFIG_GLOBAL at call time (opc-gh-seed.sh: gh
# credentials, GitHub URL rewrites). Idempotent: every run rewrites both files
# atomically, so a rotated key or a moved relay takes effect on the next boot.
set -eu

[ "$#" -eq 2 ] || { echo "usage: opc-agent-gitconfig.sh <home> <relay_url>" >&2; exit 2; }
home="$1"
relay_url="$2"
dir="$home/.opc/git"
config="$dir/config"
keyfile="$dir/.nostr-key"
nsec_file="$home/.agent.nsec"
uid="${HERMES_UID:-10000}"
gid="${HERMES_GID:-10000}"

if [ "$(id -u)" = 0 ]; then
    # Numeric ids: the frontdoor image has no passwd entry for 10000 (see
    # opc-hermes-acp.sh). No supplementary groups: nothing here needs nix.
    exec setpriv --reuid="$uid" --regid="$gid" --clear-groups "$0" "$@"
fi

[ -s "$nsec_file" ] || { echo "opc-agent-gitconfig: no agent key at $nsec_file" >&2; exit 1; }

umask 077
for _p in "$home/.opc" "$dir"; do
    if [ -L "$_p" ]; then
        echo "opc-agent-gitconfig: replacing symlink $_p -> $(readlink "$_p") with a directory" >&2
        rm -f "$_p"
    fi
    if [ -e "$_p" ] && [ ! -d "$_p" ]; then
        echo "opc-agent-gitconfig: $_p exists and is not a directory; refusing" >&2
        exit 1
    fi
done
unset _p
mkdir -p "$dir"
chmod 0700 "$dir"

# Everything below runs in one python3 pass: the secret is read from the file
# and written to the keyfile by python itself, so it never sits in a shell
# variable or on a command line. The config is written directly (not with
# `git config --add`, which would fold a repeated [user] section into the first
# one and reorder the entries away from git.rs's order).
include=""
if [ -n "${GIT_CONFIG_GLOBAL:-}" ] && [ "$GIT_CONFIG_GLOBAL" != "$config" ]; then
    include="$GIT_CONFIG_GLOBAL"
fi
OPC_GIT_INCLUDE="$include" python3 - "$nsec_file" "$keyfile" "$config" "$relay_url" <<'PY'
import os, sys, unicodedata
from urllib.parse import urlsplit

nsec_file, keyfile, config, relay_url = sys.argv[1:]
include = os.environ.get("OPC_GIT_INCLUDE", "")

# ── bech32 (BIP-173), enough for nsec decode / npub encode ──
CHARSET = "qpzry9x8gf2tvdw0s3jn54khce6mua7l"
def _polymod(values):
    gen = [0x3b6a57b2, 0x26508e6d, 0x1ea119fa, 0x3d4233dd, 0x2a1462b3]
    chk = 1
    for v in values:
        top = chk >> 25
        chk = (chk & 0x1ffffff) << 5 ^ v
        for i in range(5):
            chk ^= gen[i] if ((top >> i) & 1) else 0
    return chk
def _hrp_expand(hrp):
    return [ord(x) >> 5 for x in hrp] + [0] + [ord(x) & 31 for x in hrp]
def _convertbits(data, frombits, tobits, pad):
    acc = bits = 0
    out = []
    maxv = (1 << tobits) - 1
    for value in data:
        acc = (acc << frombits) | value
        bits += frombits
        while bits >= tobits:
            bits -= tobits
            out.append((acc >> bits) & maxv)
    if pad and bits:
        out.append((acc << (tobits - bits)) & maxv)
    elif not pad and (bits >= frombits or ((acc << (tobits - bits)) & maxv)):
        raise ValueError("invalid bech32 padding")
    return out
def bech32_encode(hrp, data):
    d5 = _convertbits(data, 8, 5, True)
    pm = _polymod(_hrp_expand(hrp) + d5 + [0] * 6) ^ 1
    return hrp + "1" + "".join(CHARSET[d] for d in d5 + [(pm >> 5 * (5 - i)) & 31 for i in range(6)])
def bech32_decode(text, want_hrp):
    text = text.lower()
    hrp, _, rest = text.rpartition("1")
    if hrp != want_hrp or len(rest) < 6:
        raise ValueError("not an " + want_hrp)
    d5 = [CHARSET.index(c) for c in rest]
    if _polymod(_hrp_expand(hrp) + d5) != 1:
        raise ValueError("bad bech32 checksum")
    return bytes(_convertbits(d5[:-6], 5, 8, False))

# ── secp256k1: x-only public key (the Nostr pubkey) ──
P = 2**256 - 2**32 - 977
N = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141
G = (0x79BE667EF9DCBBAC55A06295CE870B07029BFCDB2DCE28D959F2815B16F81798,
     0x483ADA7726A3C4655DA4FBFC0E1108A8FD17B448A68554199C47D08FFB10D4B8)
def _add(a, b):
    if a is None: return b
    if b is None: return a
    if a[0] == b[0] and (a[1] + b[1]) % P == 0: return None
    if a == b:
        lam = 3 * a[0] * a[0] * pow(2 * a[1], -1, P) % P
    else:
        lam = (b[1] - a[1]) * pow(b[0] - a[0], -1, P) % P
    x = (lam * lam - a[0] - b[0]) % P
    return (x, (lam * (a[0] - x) - a[1]) % P)
def _mul(k, pt):
    acc = None
    while k:
        if k & 1: acc = _add(acc, pt)
        pt = _add(pt, pt)
        k >>= 1
    return acc

raw = open(nsec_file, encoding="utf-8").read().strip()
try:
    secret = bech32_decode(raw, "nsec") if raw.startswith("nsec1") else bytes.fromhex(raw)
except ValueError:
    secret = b""
d = int.from_bytes(secret, "big")
if len(secret) != 32 or not 0 < d < N:
    sys.exit("opc-agent-gitconfig: agent key is not a valid secp256k1 secret (hex or nsec)")
pub = _mul(d, G)[0].to_bytes(32, "big").hex()

# ── relay URL → credential scope, as git.rs does with the url crate ──
u = urlsplit(relay_url.strip())
scheme = {"wss": "https", "https": "https", "ws": "http", "http": "http"}.get(u.scheme.lower())
try:
    port = u.port
except ValueError:
    port = -1
if scheme is None or not u.hostname or port == -1:
    sys.exit(f"opc-agent-gitconfig: unsupported relay URL {relay_url!r}")
host = u.hostname.lower()
if ":" in host:
    host = f"[{host}]"
netloc = host
if port is not None and port != {"https": 443, "http": 80}[scheme]:
    netloc += f":{port}"
if u.username is not None:
    netloc = u.username + (f":{u.password}" if u.password is not None else "") + "@" + netloc
scope = f"{scheme}://{netloc}{u.path or '/'}".rstrip("/")
# identity_entries: a localhost / 127.* relay gets the stable host "buzz".
email_host = "buzz" if host.startswith("localhost") or host.startswith("127.") else host

# user.name: git.rs sanitize_git_user_name over BUZZ_ACP_DISPLAY_NAME, else the npub.
name = None
display = os.environ.get("BUZZ_ACP_DISPLAY_NAME")
if display is not None:
    words = ["".join(c for c in w if unicodedata.category(c) not in ("Cc", "Cf") and c not in "<>")
             for w in display.split()]
    cand = " ".join(w for w in words if w)[:80].rstrip()
    if any(not (c <= " " or c in "\"',:;<>\\") for c in cand):
        name = cand
if name is None:
    name = bech32_encode("npub", bytes.fromhex(pub))

# ── write: keyfile (0600 from creation, O_EXCL temp + atomic rename) ──
def write_private(path, text):
    tmp = f"{path}.tmp.{os.getpid()}"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.write(text)
    os.replace(tmp, path)

def q(value):
    return '"' + value.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n").replace("\t", "\\t") + '"'

write_private(keyfile, secret.hex())

# Sections in git.rs order; a repeated header keeps `git config --list` in that order.
entries = []
if include:
    entries.append(("include", None, "path", include))
cred = f"{scope}/git"
entries += [
    ("credential", cred, "helper", ""),
    ("credential", cred, "helper", "nostr"),
    ("credential", cred, "useHttpPath", "true"),
    ("user", None, "name", name),
    ("user", None, "email", f"{pub}@{email_host}"),
    ("gpg", None, "format", "x509"),
    ("gpg", "x509", "program", "git-sign-nostr"),
    ("commit", None, "gpgSign", "true"),
    ("tag", None, "gpgSign", "true"),
    ("user", None, "signingkey", pub),
    ("nostr", None, "keyfile", keyfile),
]
lines = ["# Written by opc-agent-gitconfig.sh on every frontdoor boot; edits are overwritten."]
current = object()
for section, sub, var, value in entries:
    header = (section, sub)
    if header != current:
        lines.append(f"[{section}]" if sub is None else f"[{section} {q(sub)}]")
        current = header
    lines.append(f"\t{var} = {q(value)}")
write_private(config, "\n".join(lines) + "\n")
PY

echo "GIT_CONFIG_GLOBAL=$config"
