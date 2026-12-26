#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
#
# Packages the scenario tweaks (docs/scenarios.md) as one .deb per package in
# tests/scenarios/packages.txt, so that Safe Mode finds each tweak's package
# in dpkg's database as it would on any device:
#
#   scripts/package-scenarios.sh <scenarios-dir> <version> <out-dir> [rootless|roothide]
#
# <scenarios-dir> is what scripts/build-scenarios.sh built, with universal
# binaries. "burrow-tests scenarios" installs the packages on the device.

set -eu

if [ "$#" -ne 3 ] && [ "$#" -ne 4 ]; then
    echo "usage: $0 <scenarios-dir> <version> <out-dir> [rootless|roothide]" >&2
    exit 2
fi
scenarios=$1
version=$2
out=$3
scheme=${4:-rootless}
case "$scheme" in
    rootless)
        architecture=iphoneos-arm64
        jb=/var/jb
        ;;
    roothide)
        architecture=iphoneos-arm64e
        jb=
        ;;
    *)
        echo "unknown scheme: $scheme" >&2
        exit 2
        ;;
esac

mkdir -p "$out"
grep -v '^#' tests/scenarios/packages.txt | while read -r package items; do
    [ -n "$package" ] || continue
    stage=$(mktemp -d)
    chmod 0755 "$stage"
    mkdir -p "$stage/DEBIAN" "$stage$jb/usr/lib/TweakInject"
    tweaks=
    for item in $items; do
        case "$item" in
            lib:*)
                install -m 0755 "$scenarios/${item#lib:}" "$stage$jb/usr/lib/${item#lib:}"
                ;;
            *)
                install -m 0755 "$scenarios/ScenarioInject/$item.dylib" "$stage$jb/usr/lib/TweakInject/$item.dylib"
                install -m 0644 "$scenarios/ScenarioInject/$item.plist" "$stage$jb/usr/lib/TweakInject/$item.plist"
                tweaks="$tweaks${tweaks:+ and }$item"
                ;;
        esac
    done
    cat > "$stage/DEBIAN/control" <<CONTROL
Package: $package
Name: Burrow Scenario ${package##*.}
Version: $version
Architecture: $architecture
Section: Development
Maintainer: Ultra Team
Author: Ultra Team
Depends: com.nexusjb.burrow-tests
Homepage: https://github.com/codling-app/burrow
Description: A test tweak for Burrow's scenario benchmark
 $tweaks, which crash only in the scenario programs of burrow-tests, on
 purpose. Installed by "burrow-tests scenarios" and removed by
 "burrow-tests scenarios remove".
CONTROL
    dpkg-deb -Zxz --root-owner-group --build "$stage" "$out/${package}_${version}_${architecture}.deb" >/dev/null
    rm -rf "$stage"
done
