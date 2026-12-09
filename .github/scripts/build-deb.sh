#!/bin/bash
# Build Debian source and binary packages of this tree.
#
# Usage: build-deb.sh <output-dir>
#
# Run from the top of the source tree, inside a Debian system (or container)
# where build dependencies can be installed with apt.
#
# Packaging: uses debian/ from this repository as it is. Without one, the
# packaging is fetched from the Debian GNOME team's repository on Salsa,
# Debian patches that no longer apply to this tree are dropped, and the
# libadwaita build dependency follows the minimum version in meson.build.
#
# Version: <upstream version from meson.build>+git<date>.<commit>-1~<suite>,
# so every CI build gets a unique version that sorts above the release it is
# based on.

set -euo pipefail

OUT=$(realpath -m "${1:?usage: build-deb.sh <output-dir>}")
SALSA_URL=${SALSA_URL:-https://salsa.debian.org/gnome-team/simple-scan.git}
SALSA_BRANCHES=${SALSA_BRANCHES:-"debian/latest debian/master master"}

export DEBIAN_FRONTEND=noninteractive
export DEBFULLNAME=${DEBFULLNAME:-"simple-scan CI"}
export DEBEMAIL=${DEBEMAIL:-"ci@invalid"}
export DEVSCRIPTS_CHECK_DIRNAME_LEVEL=0

src=$(pwd)
parent=$(dirname "$src")

# --- Packaging -------------------------------------------------------------
if [ ! -d debian ]; then
    echo "::notice::No debian/ directory in the repository, using packaging from $SALSA_URL"
    tmp=$(mktemp -d)
    for br in $SALSA_BRANCHES; do
        if git clone -q --depth 1 -b "$br" "$SALSA_URL" "$tmp/pkg" 2>/dev/null; then
            echo "Fetched packaging from branch $br"
            break
        fi
    done
    [ -d "$tmp/pkg/debian" ] || { echo "::error::Could not fetch debian/ from $SALSA_URL"; exit 1; }
    cp -a "$tmp/pkg/debian" debian
    fetched=1

    # Keep only the Debian patches that still apply on top of this tree.
    if [ -s debian/patches/series ]; then
        check="$tmp/check"
        mkdir "$check"
        git archive HEAD | tar -x -C "$check"
        : > "$tmp/series"
        grep -v '^\s*#' debian/patches/series | awk 'NF {print $1}' | while read -r p; do
            if patch -d "$check" -p1 -s -f --dry-run < "debian/patches/$p" > /dev/null 2>&1; then
                patch -d "$check" -p1 -s -f < "debian/patches/$p" > /dev/null
                echo "$p" >> "$tmp/series"
            else
                echo "::warning::Dropping Debian patch that no longer applies: $p"
            fi
        done
        cp "$tmp/series" debian/patches/series
    fi

    # The fork may require an older libadwaita than Debian's packaging does
    # (e.g. to build on trixie): take the minimum version from meson.build.
    adw_min=$(sed -n "s/.*dependency *( *'libadwaita-1', *version: *'>= *\([0-9.]*\)'.*/\1/p" meson.build)
    if [ -n "$adw_min" ]; then
        sed -i -E "s/libadwaita-1-dev \(>= [^)]*\)/libadwaita-1-dev (>= $adw_min)/" debian/control
        echo "Build-Depends: libadwaita-1-dev (>= $adw_min), as in meson.build"
    fi

    # Debian's packaging targets unstable and may use a debhelper compat
    # level that this release's debhelper does not offer yet (trixie: 13).
    dh_max=$(apt-cache show --no-all-versions debhelper \
        | grep '^Provides:' \
        | grep -o 'debhelper-compat (= [0-9]*)' | grep -o '[0-9]*' | sort -n | tail -n1)
    dh_want=$(grep -o 'debhelper-compat (= [0-9]*)' debian/control | grep -o '[0-9]*' || true)
    if [ -n "$dh_max" ] && [ -n "$dh_want" ] && [ "$dh_want" -gt "$dh_max" ]; then
        sed -i "s/debhelper-compat (= $dh_want)/debhelper-compat (= $dh_max)/" debian/control
        echo "::notice::Lowered debhelper compat level from $dh_want to $dh_max for this release"
        # Below compat 14, dh_auto_install of a single binary package
        # installs straight into debian/<package>, not debian/tmp, so an
        # .install file that picks files from debian/tmp has nothing to find.
        # Compat 14 also adds ${misc:Depends} and ${shlibs:Depends} by itself.
        if [ "$dh_max" -lt 14 ] && ! grep -q 'shlibs:Depends' debian/control; then
            sed -i -E '/^Package:/,/^$/{s/^Depends:[[:space:]]*/Depends: ${misc:Depends}, ${shlibs:Depends}, /}' debian/control
            echo "::notice::Added \${misc:Depends}, \${shlibs:Depends} for compat $dh_max"
        fi
        if [ "$dh_max" -lt 14 ] && [ "$(grep -c '^Package:' debian/control)" -eq 1 ]; then
            for f in debian/*.install debian/install; do
                [ -e "$f" ] || continue
                rm "$f"
                echo "::notice::Removed $f (single binary package, compat $dh_max)"
            done
        fi
    fi
fi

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

# Older gnome-pkg-tools (trixie) regenerate debian/control from
# debian/control.in in dh_gnome_clean; newer packaging no longer ships it.
if [ -n "${fetched:-}" ] && [ ! -e debian/control.in ] && grep -qs 'control.in' /usr/bin/dh_gnome_clean; then
    cp debian/control debian/control.in
    echo "::notice::Added debian/control.in for this release's dh_gnome_clean"
fi
dpkg-buildpackage -us -uc -sa

# --- Collect ---------------------------------------------------------------
mkdir -p "$OUT"
for changes in "$parent/${pkg}_${version}_"*.changes; do
    dcmd cp "$changes" "$OUT/"
done
ls -l "$OUT"
