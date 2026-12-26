#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
#
# Packages Burrow for a rootless jailbreak or for RootHide:
#
#   scripts/package-burrow.sh <build-dir> <version> <out-dir> [rootless|roothide]
#
# <build-dir> holds the universal (arm64 and arm64e) BurrowLoader.dylib,
# CydiaSubstrate, burrowd and burrowctl, built for that scheme. The package
# replaces ElleKit: it provides mobilesubstrate and libhooker, as ElleKit's
# package does, and conflicts with it. Its links are the files the
# jailbreak and the tweaks use: usr/lib/TweakLoader.dylib, which Dopamine
# loads into every new process, leads to Burrow's loader, and
# CydiaSubstrate.framework, libsubstrate, libhooker and libblackjack lead to
# Burrow's engine. Tweaks go into usr/lib/TweakInject, and
# Library/MobileSubstrate/DynamicLibraries is a link to it.
#
# rootless (iphoneos-arm64): the files go under /var/jb, which every path in
# the package names. roothide (iphoneos-arm64e): the files go into the hidden
# root, which RootHide's dpkg, launchctl and shell see as /, so the paths in
# the scripts and the launch daemon start there, and the links are relative,
# since a link that names the hidden root would break when it moves.

set -eu

if [ "$#" -ne 3 ] && [ "$#" -ne 4 ]; then
    echo "usage: $0 <build-dir> <version> <out-dir> [rootless|roothide]" >&2
    exit 2
fi
build=$1
version=$2
out=$3
scheme=${4:-rootless}
package=com.nexusjb.burrow
case "$scheme" in
    rootless)
        architecture=iphoneos-arm64
        jb=/var/jb
        loader_link=/var/jb/usr/lib/burrow/BurrowLoader.dylib
        framework_link=/var/jb/usr/lib/burrow/CydiaSubstrate.framework/CydiaSubstrate
        library_link=$framework_link
        tweaks_link=/var/jb/usr/lib/TweakInject
        ;;
    roothide)
        architecture=iphoneos-arm64e
        jb=
        loader_link=burrow/BurrowLoader.dylib
        framework_link=../../../usr/lib/burrow/CydiaSubstrate.framework/CydiaSubstrate
        library_link=burrow/CydiaSubstrate.framework/CydiaSubstrate
        tweaks_link=../../usr/lib/TweakInject
        ;;
    *)
        echo "unknown scheme: $scheme" >&2
        exit 2
        ;;
esac

if ! printf '%s\n' "$version" | grep -Eq '^[0-9]+(\.[0-9]+){1,3}([~+][0-9A-Za-z.]+)?$'; then
    echo "invalid version: $version" >&2
    exit 1
fi
for file in BurrowLoader.dylib CydiaSubstrate burrowd burrowctl; do
    if [ ! -f "$build/$file" ]; then
        echo "missing: $build/$file" >&2
        exit 1
    fi
done

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
chmod 0755 "$stage"
root="$stage$jb"
mkdir -p "$root/usr/lib/burrow/CydiaSubstrate.framework" "$root/usr/libexec/burrow" "$root/usr/bin" \
    "$root/Library/LaunchDaemons" "$root/usr/share/doc/burrow" "$stage/DEBIAN"
install -m 0755 "$build/BurrowLoader.dylib" "$root/usr/lib/burrow/BurrowLoader.dylib"
install -m 0755 "$build/CydiaSubstrate" "$root/usr/lib/burrow/CydiaSubstrate.framework/CydiaSubstrate"
install -m 0755 "$build/burrowd" "$root/usr/libexec/burrow/burrowd"
install -m 0755 "$build/burrowctl" "$root/usr/bin/burrowctl"
install -m 0644 LICENSE "$root/usr/share/doc/burrow/LICENSE"

# The files the jailbreak and the tweaks use, as ElleKit's package has them.
mkdir -p "$root/usr/lib/TweakInject" "$root/Library/MobileSubstrate" \
    "$root/Library/Frameworks/CydiaSubstrate.framework"
ln -s "$loader_link" "$root/usr/lib/TweakLoader.dylib"
ln -s "$framework_link" "$root/Library/Frameworks/CydiaSubstrate.framework/CydiaSubstrate"
for library in libsubstrate libhooker libblackjack; do
    ln -s "$library_link" "$root/usr/lib/$library.dylib"
done
ln -s "$tweaks_link" "$root/Library/MobileSubstrate/DynamicLibraries"

cat > "$root/Library/LaunchDaemons/com.nexusjb.burrowd.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>com.nexusjb.burrowd</string>
	<key>ProgramArguments</key>
	<array>
		<string>$jb/usr/libexec/burrow/burrowd</string>
	</array>
	<key>RunAtLoad</key>
	<true/>
	<key>KeepAlive</key>
	<true/>
	<key>UserName</key>
	<string>root</string>
	<key>ProcessType</key>
	<string>Background</string>
</dict>
</plist>
PLIST
chmod 0644 "$root/Library/LaunchDaemons/com.nexusjb.burrowd.plist"

# Provides, Conflicts and Replaces name what ElleKit's package names, so
# that apt puts Burrow in ElleKit's place and back, and tweaks that depend on
# mobilesubstrate or libhooker take either. libsubstitute is not provided.
cat > "$stage/DEBIAN/control" <<CONTROL
Package: $package
Name: Burrow
Version: $version
Architecture: $architecture
Section: Tweak Injection
Depends: firmware (>= 15.0)
Provides: mobilesubstrate (= 99), org.coolstar.libhooker (= 1.6.9)
Conflicts: ellekit, mobilesubstrate, org.coolstar.libhooker, com.ex.substitute, science.xnu.substitute, com.saurik.substrate.safemode
Replaces: ellekit, mobilesubstrate, org.coolstar.libhooker, com.ex.libsubstitute
Maintainer: Ultra Team
Author: Ultra Team
Homepage: https://github.com/codling-app/burrow
Description: Tweak injection platform
 Burrow loads tweaks and hooks for them in place of ElleKit, with code of
 its own. It keeps a crash log of every crash with tweaks loaded and names
 the tweak each one points to, as a suspect. Its experimental Safe Mode
 turns off a tweak's package only in an app that keeps crashing the same
 way, or that stops responding while the tweak loads, and nowhere else. If
 Burrow itself crashes, or SpringBoard crashes twice soon after an install,
 its guard turns every tweak off until you turn them back on. Installing it
 removes ElleKit; installing ElleKit removes it. Run burrowctl status.
CONTROL

# The preinst checks the chip and the jailbreak, makes room for the tweak
# directory's link, and takes away an older Burrow's diversions
# (scripts/preinst.sh). It is written for /var/jb; on RootHide its paths
# start at the hidden root.
sed "s|/var/jb|$jb|g" scripts/preinst.sh > "$stage/DEBIAN/preinst"
chmod 0755 "$stage/DEBIAN/preinst"
cat > "$stage/DEBIAN/postinst" <<SCRIPT
#!$jb/bin/sh
# SPDX-License-Identifier: Apache-2.0
mkdir -p $jb/var/lib/burrow/crashes $jb/etc/burrow
# The older Burrow's guard files for the engine, from before it replaced
# ElleKit.
rm -f $jb/var/lib/burrow/engine-trial.plist $jb/var/lib/burrow/engine-guard.plist
# The prerm stops burrowd. When dpkg backs out of an upgrade or a removal,
# as when the new version's preinst refuses the device, burrowd starts again.
case "\$1" in
    configure | abort-upgrade | abort-remove | abort-deconfigure)
        if [ "\$1" = configure ]; then
            # From now on the guard watches, most closely for 15 minutes.
            $jb/usr/bin/burrowctl trial >/dev/null 2>&1 || true
        fi
        launchctl unload $jb/Library/LaunchDaemons/com.nexusjb.burrowd.plist >/dev/null 2>&1 || true
        launchctl load -w $jb/Library/LaunchDaemons/com.nexusjb.burrowd.plist || true
        ;;
esac
exit 0
SCRIPT
cat > "$stage/DEBIAN/prerm" <<SCRIPT
#!$jb/bin/sh
# SPDX-License-Identifier: Apache-2.0
launchctl unload $jb/Library/LaunchDaemons/com.nexusjb.burrowd.plist >/dev/null 2>&1 || true
exit 0
SCRIPT
cat > "$stage/DEBIAN/postrm" <<SCRIPT
#!$jb/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Without Burrow nothing reads the guard's marker; an install later starts
# with the tweaks on.
if [ "\$1" = remove ] || [ "\$1" = purge ]; then
    rm -f $jb/etc/burrow/tweaks-off $jb/var/lib/burrow/guard.plist $jb/var/lib/burrow/trial.plist
fi
if [ "\$1" = purge ]; then
    rm -rf $jb/var/lib/burrow
fi
exit 0
SCRIPT
chmod 0755 "$stage/DEBIAN/postinst" "$stage/DEBIAN/prerm" "$stage/DEBIAN/postrm"

mkdir -p "$out"
deb="$out/${package}_${version}_${architecture}.deb"
dpkg-deb -Zxz --root-owner-group --build "$stage" "$deb" >/dev/null
echo "$deb"
