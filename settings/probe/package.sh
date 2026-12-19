#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
#
# Builds the Settings probe and packages it for rootless and RootHide.
# Usage: settings/probe/package.sh VERSION OUTPUT_DIRECTORY
set -eu
version=$1
out=$2
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
mkdir -p "$out"
for arch in arm64 arm64e; do
    xcrun --sdk iphoneos clang -arch "$arch" -mios-version-min=15.0 -O2 -Wall -Wextra -Werror \
        -dynamiclib -fvisibility=hidden -framework CoreFoundation -lobjc \
        -o "$work/probe-$arch.dylib" "$here/probe.c"
done
lipo -create "$work/probe-arm64.dylib" "$work/probe-arm64e.dylib" -output "$work/BurrowSettingsProbe.dylib"
ldid -S "$work/BurrowSettingsProbe.dylib"
for scheme in rootless roothide; do
    root="$work/$scheme"
    if [ "$scheme" = rootless ]; then
        prefix=/var/jb
        arch=iphoneos-arm64
    else
        prefix=
        arch=iphoneos-arm64e
    fi
    mkdir -p "$root/DEBIAN" "$root$prefix/Library/MobileSubstrate/DynamicLibraries"
    cp "$work/BurrowSettingsProbe.dylib" "$here/BurrowSettingsProbe.plist" \
        "$root$prefix/Library/MobileSubstrate/DynamicLibraries/"
    cat > "$root/DEBIAN/control" <<CONTROL
Package: com.nexusjb.burrow-settings-probe
Name: Burrow Settings Probe
Version: $version
Architecture: $arch
Description: A diagnostic for building Burrow Settings. It records which screens the Settings app shows, in /var/mobile/Documents/burrow-settings-probe.log, and changes nothing. For testing only.
Section: Development
Depends: firmware (>= 15.0)
Maintainer: Ultra Team
Author: Ultra Team
Homepage: https://github.com/Nexus-jb/burrow
CONTROL
    dpkg-deb -Zxz --root-owner-group -b "$root" "$out/com.nexusjb.burrow-settings-probe_${version}_$arch.deb"
done
(cd "$out" && shasum -a 256 ./*.deb | sed 's| \./| |' > SHA256SUMS)
