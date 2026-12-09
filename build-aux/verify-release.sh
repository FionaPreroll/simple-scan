#!/bin/bash
# verify-release.sh: check that simple-scan release files were built by the
# CI of github.com/FionaPreroll/simple-scan (workflow ci.yml on main).
#
# It checks the signed SLSA build provenance that CI creates for every
# release (GitHub artifact attestation, keyless Sigstore signature). It uses
# cosign and the public Sigstore infrastructure; no GitHub login needed.
#
# Usage:
#   verify-release.sh FILE...              verify files you downloaded
#   verify-release.sh --download [NAME...] download files from the "latest"
#                                          release into the current directory,
#                                          then verify them (default: all
#                                          .deb and .flatpak files)
# Options:
#   --bundle FILE   use this Sigstore bundle (e.g. simple-scan.sigstore.json
#                   from the release) instead of fetching it from GitHub's
#                   attestation API by the file's SHA-256
#
# Without --bundle, all attestations GitHub has for the file are fetched
# (through their "bundle_url" when the API does not inline the bundle) and
# tried in turn; the file is OK if one of them verifies.
#
# Needs: cosign (2.4 or newer), curl, sha256sum, python3.
# Exit status: 0 if every file verified, 1 otherwise.

set -euo pipefail

REPO=FionaPreroll/simple-scan
IDENTITY="https://github.com/$REPO/.github/workflows/ci.yml@refs/heads/main"
ISSUER=https://token.actions.githubusercontent.com
DEFAULT_FILES="simple-scan-trixie-amd64.deb simple-scan-testing-amd64.deb simple-scan-x86_64.flatpak"

die() { echo "verify-release: $*" >&2; exit 2; }

for tool in cosign curl sha256sum python3; do
    command -v "$tool" > /dev/null || die "$tool is not installed"
done

download=
bundle=
files=()
while [ $# -gt 0 ]; do
    case "$1" in
        --download) download=1 ;;
        --bundle) [ $# -ge 2 ] || die "--bundle needs a file"; bundle=$2; shift ;;
        -h|--help) sed -n '2,/^$/s/^# \{0,1\}//p' "$0"; exit 0 ;;
        -*) die "unknown option $1 (see --help)" ;;
        *) files+=("$1") ;;
    esac
    shift
done

if [ -n "$download" ]; then
    [ ${#files[@]} -gt 0 ] || read -r -a files <<< "$DEFAULT_FILES"
    for f in "${files[@]}"; do
        echo "Downloading $f"
        curl -fsSL -o "$f" "https://github.com/$REPO/releases/download/latest/$f"
    done
fi
[ ${#files[@]} -gt 0 ] || die "no files given (see --help)"

# cosign 2.x needs --new-bundle-format for this bundle format; cosign 3
# uses it by default. Ask cosign itself: distribution builds (e.g. Debian's)
# report "GitVersion: devel", so the version number cannot be parsed.
if cosign verify-blob-attestation --help 2>&1 | grep -q -- '--new-bundle-format'; then
    bundle_flag=(--new-bundle-format)
else
    bundle_flag=()
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# fetch.py REPO DIGEST OUTDIR: write every attestation bundle that GitHub's
# API has for sha256:DIGEST to OUTDIR/N.json. The API usually leaves "bundle"
# empty and links a snappy-compressed copy ("bundle_url") instead, so this
# includes a small snappy decoder. Exit 1 if there is none.
cat > "$tmp/fetch.py" <<'EOF'
import json, sys, urllib.error, urllib.request

def unsnappy(b):
    n = shift = i = 0
    while True:
        c = b[i]; i += 1
        n |= (c & 0x7f) << shift; shift += 7
        if c < 0x80:
            break
    out = bytearray()
    while i < len(b):
        tag = b[i]; i += 1
        kind = tag & 3
        if kind == 0:
            ln = tag >> 2
            if ln >= 60:
                nb = ln - 59
                ln = int.from_bytes(b[i:i + nb], "little"); i += nb
            ln += 1
            out += b[i:i + ln]; i += ln
            continue
        if kind == 1:
            ln = ((tag >> 2) & 7) + 4
            off = ((tag >> 5) << 8) | b[i]; i += 1
        elif kind == 2:
            ln = (tag >> 2) + 1
            off = int.from_bytes(b[i:i + 2], "little"); i += 2
        else:
            ln = (tag >> 2) + 1
            off = int.from_bytes(b[i:i + 4], "little"); i += 4
        if off == 0 or off > len(out):
            raise ValueError("corrupt snappy data")
        for _ in range(ln):
            out.append(out[-off])
    if len(out) != n:
        raise ValueError("corrupt snappy data")
    return bytes(out)

def get(url):
    req = urllib.request.Request(url, headers={"User-Agent": "simple-scan-verify-release"})
    with urllib.request.urlopen(req, timeout=60) as r:
        return r.read()

repo, digest, outdir = sys.argv[1:4]
try:
    data = json.loads(get(f"https://api.github.com/repos/{repo}/attestations/sha256:{digest}"))
except urllib.error.HTTPError as e:
    sys.exit(1 if e.code == 404 else f"GitHub API: {e}")
n = 0
for att in data.get("attestations", []):
    bundle = att.get("bundle")
    if bundle is None and att.get("bundle_url"):
        bundle = json.loads(unsnappy(get(att["bundle_url"])))
    if bundle is not None:
        with open(f"{outdir}/{n}.json", "w") as f:
            json.dump(bundle, f)
        n += 1
sys.exit(0 if n else 1)
EOF

failed=0
for f in "${files[@]}"; do
    echo
    echo "== $f"
    if [ ! -f "$f" ]; then
        echo "FAILED: file not found"; failed=1; continue
    fi
    digest=$(sha256sum "$f" | cut -d' ' -f1)
    echo "sha256: $digest"

    bundles=()
    if [ -n "$bundle" ]; then
        bundles=("$bundle")
    else
        mkdir "$tmp/$digest"
        if ! python3 -I "$tmp/fetch.py" "$REPO" "$digest" "$tmp/$digest"; then
            echo "FAILED: GitHub has no attestation for this file (not built by $REPO CI, or modified)"
            failed=1; continue
        fi
        bundles=("$tmp/$digest"/*.json)
    fi

    # GitHub can hold several attestations for one file (e.g. a release
    # attestation next to the build provenance): one of them must verify.
    b=
    for candidate in "${bundles[@]}"; do
        if cosign verify-blob-attestation "$f" \
                --bundle "$candidate" "${bundle_flag[@]}" \
                --type slsaprovenance1 \
                --certificate-oidc-issuer "$ISSUER" \
                --certificate-identity "$IDENTITY" > "$tmp/cosign.log" 2>&1; then
            b=$candidate
            break
        fi
    done
    if [ -z "$b" ]; then
        sed 's/^/  /' "$tmp/cosign.log"
        echo "FAILED: signature or provenance does not match"
        failed=1; continue
    fi

    # The provenance is verified now; show where the file comes from.
    python3 -I - "$b" <<'EOF'
import base64, json, sys
bundle = json.load(open(sys.argv[1]))
stmt = json.loads(base64.b64decode(bundle["dsseEnvelope"]["payload"]))
pred = stmt["predicate"]
wf = pred["buildDefinition"]["externalParameters"]["workflow"]
commit = pred["buildDefinition"]["resolvedDependencies"][0]["digest"].get("gitCommit", "?")
run = pred["runDetails"]["metadata"].get("invocationId", "?")
print(f"built from: {wf['repository']} commit {commit}")
print(f"workflow:   {wf['path']} on {wf['ref']}")
print(f"CI run:     {run}")
EOF
    echo "OK: built by $REPO CI"
done

echo
if [ "$failed" -eq 0 ]; then
    echo "All files verified."
else
    echo "Verification FAILED for at least one file."
fi
exit "$failed"
