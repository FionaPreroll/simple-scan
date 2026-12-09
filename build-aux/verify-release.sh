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
# uses it by default and no longer has the flag.
cosign_major=$(cosign version 2>&1 | sed -n 's/^GitVersion:[[:space:]]*v\{0,1\}\([0-9][0-9]*\)\..*/\1/p')
[ -n "$cosign_major" ] || die "cannot tell the cosign version"
if [ "$cosign_major" -lt 2 ]; then
    die "cosign $cosign_major.x is too old, 2.4 or newer is needed"
elif [ "$cosign_major" -eq 2 ]; then
    bundle_flag=(--new-bundle-format)
else
    bundle_flag=()
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

failed=0
for f in "${files[@]}"; do
    echo
    echo "== $f"
    if [ ! -f "$f" ]; then
        echo "FAILED: file not found"; failed=1; continue
    fi
    digest=$(sha256sum "$f" | cut -d' ' -f1)
    echo "sha256: $digest"

    if [ -n "$bundle" ]; then
        b=$bundle
    else
        b="$tmp/$digest.json"
        if ! curl -fsSL "https://api.github.com/repos/$REPO/attestations/sha256:$digest" \
                | python3 -c 'import sys, json; print(json.dumps(json.load(sys.stdin)["attestations"][0]["bundle"]))' \
                > "$b" 2> /dev/null; then
            echo "FAILED: GitHub has no attestation for this file (not built by $REPO CI, or modified)"
            failed=1; continue
        fi
    fi

    if ! cosign verify-blob-attestation "$f" \
            --bundle "$b" "${bundle_flag[@]}" \
            --type slsaprovenance1 \
            --certificate-oidc-issuer "$ISSUER" \
            --certificate-identity "$IDENTITY" > "$tmp/cosign.log" 2>&1; then
        sed 's/^/  /' "$tmp/cosign.log"
        echo "FAILED: signature or provenance does not match"
        failed=1; continue
    fi

    # The provenance is verified now; show where the file comes from.
    python3 - "$b" <<'EOF'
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
