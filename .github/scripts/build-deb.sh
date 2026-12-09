#!/bin/bash
# Build Debian source and binary packages of this tree.
#
# Usage: build-deb.sh <output-dir>
#
# Run from the top of the source tree, inside a Debian system (or container)
# where build dependencies can be installed with apt.
#
# Packaging: uses debian/ from this repository as it is.
#
# Version: <upstream version from meson.build>+git<date>.<commit>-1~<suite>,
# so every CI build gets a unique version that sorts above the release it is
# based on.

set -euo pipefail

OUT=$(realpath -m "${1:?usage: build-deb.sh <output-dir>}")

export DEBIAN_FRONTEND=noninteractive
export DEBFULLNAME=${DEBFULLNAME:-"simple-scan CI"}
export DEBEMAIL=${DEBEMAIL:-"ci@invalid"}
export DEVSCRIPTS_CHECK_DIRNAME_LEVEL=0

src=$(pwd)
parent=$(dirname "$src")

# --- Packaging -------------------------------------------------------------
[ -f debian/control ] || { echo "::error::No debian/ packaging in this repository"; exit 1; }

# --- Version ---------------------------------------------------------------
pkg=$(dpkg-parsechangelog -S Source)
upstream=$(sed -n "s/^ *version: *'\([^']*\)'.*/\1/p" meson.build | head -n1)
date=$(git log -1 --format=%cd --date=format:%Y%m%d)
sha=$(git rev-parse --short=8 HEAD)
suite=$(. /etc/os-release && echo "${VERSION_CODENAME:-unstable}")
upstream_version="${upstream}+git${date}.${sha}"
version="${upstream_version}-1~${suite}"

dch --force-bad-version --newversion "$version" \
    --distribution "$suite" --force-distribution \
    "Automated build of commit $(git rev-parse HEAD)."

# --- Upstream tarball (this commit, without debian/) -----------------------
git archive --format=tar --prefix="${pkg}-${upstream_version}/" HEAD -- . ':(exclude)debian' \
    | xz -T0 > "$parent/${pkg}_${upstream_version}.orig.tar.xz"

# --- Build -----------------------------------------------------------------
apt-get build-dep -y --no-install-recommends ./

dpkg-buildpackage -us -uc -sa

# --- Collect ---------------------------------------------------------------
mkdir -p "$OUT"
for changes in "$parent/${pkg}_${version}_"*.changes; do
    dcmd cp "$changes" "$OUT/"
done
ls -l "$OUT"
