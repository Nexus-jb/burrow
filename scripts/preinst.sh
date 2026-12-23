#!/var/jb/bin/sh
# SPDX-License-Identifier: Apache-2.0
#
# The Burrow package's preinst. Burrow replaces ElleKit as the tweak loader
# and hooking engine, so before anything is unpacked it checks:
#
#   1. The chip. Burrow supports the Apple A12 chip and newer, the arm64e
#      chips with pointer authentication. The model from uname -m decides,
#      since Dopamine's bootstrap has no sysctl command. The older chips are a
#      closed list: iPhone10 (A11) and older, iPad7 (A10X) and older, and
#      every iPod. Any other device is let through.
#   2. The jailbreak. Burrow relies on the jailbreak to load
#      usr/lib/TweakLoader.dylib from its root into every new process, as
#      Dopamine and RootHide Dopamine do. Both mark their root with
#      .installed_dopamine. Without the marker nothing may load Burrow's
#      loader, so Burrow does not install.
#   3. The tweak directory. Tweaks go into usr/lib/TweakInject, and
#      Library/MobileSubstrate/DynamicLibraries is a link to it, as ElleKit
#      makes it. When DynamicLibraries is a directory, its files are moved
#      into TweakInject first, so that the package's link can take its place.
#   4. An older Burrow, which installed beside ElleKit and diverted
#      ElleKit's files with dpkg-divert to put links to its own in their
#      places. Those links and diversions are taken away, so that the
#      package's own files take the places.
#
# Paths are written for /var/jb. The RootHide package's copy has them from
# its hidden root, which its tools and shell see as /.

PATH="$PATH:/var/jb/usr/bin:/var/jb/bin:/usr/bin:/bin"

case "$1" in
    install | upgrade) ;;
    *) exit 0 ;;
esac

refuse() {
    echo "$1" >&2
    echo "Nothing was installed." >&2
    exit 1
}

model=$(uname -m 2>/dev/null) || model=
case "$model" in
    iPhone[0-9],* | iPhone10,* | iPad[0-7],* | iPod*)
        echo "Burrow needs an Apple A12 chip or newer: iPhone XS, iPhone XR or a later device." >&2
        echo "This device ($model) has an older chip, without the pointer authentication Burrow is built for. Nothing was installed." >&2
        exit 1
        ;;
esac

if [ ! -e /var/jb/.installed_dopamine ]; then
    refuse "Burrow needs a jailbreak that loads the tweak loader itself, such as Dopamine or RootHide Dopamine. This jailbreak's root has no .installed_dopamine, so nothing would load Burrow's loader."
fi

tweaks=/var/jb/usr/lib/TweakInject
dynamic=/var/jb/Library/MobileSubstrate/DynamicLibraries
if [ -e "$tweaks" ] && [ ! -d "$tweaks" ]; then
    refuse "$tweaks is there but is not a directory, so the tweaks have no place to go."
fi
if [ -d "$dynamic" ] && [ ! -L "$dynamic" ]; then
    mkdir -p "$tweaks" || refuse "$tweaks cannot be made."
    # Every name first, so that nothing moves when one is in both.
    for entry in "$dynamic"/* "$dynamic"/.[!.]* "$dynamic"/..?*; do
        if { [ -e "$entry" ] || [ -L "$entry" ]; } && { [ -e "$tweaks/${entry##*/}" ] || [ -L "$tweaks/${entry##*/}" ]; }; then
            refuse "$dynamic and $tweaks both hold ${entry##*/}, the same name; one of them has to go first."
        fi
    done
    for entry in "$dynamic"/* "$dynamic"/.[!.]* "$dynamic"/..?*; do
        if [ -e "$entry" ] || [ -L "$entry" ]; then
            mv "$entry" "$tweaks/" || refuse "$entry cannot be moved into $tweaks."
        fi
    done
    rmdir "$dynamic" || refuse "$dynamic cannot be removed."
fi

# undivert FILE: the older Burrow's link at FILE, and its diversion of
# ElleKit's file there, go away; ElleKit's file, when it is still there,
# comes back for the moment.
undivert() {
    if [ "$(dpkg-divert --listpackage "$1" 2>/dev/null)" != com.nexusjb.burrow ]; then
        return 0
    fi
    if [ -L "$1" ]; then
        case "$(readlink "$1")" in
            */burrow/* | burrow/*) rm -f "$1" || refuse "$1 cannot be removed." ;;
        esac
    fi
    dpkg-divert --package com.nexusjb.burrow --rename --remove "$1" >/dev/null ||
        refuse "The diversion of $1 cannot be removed."
}
undivert /var/jb/usr/lib/TweakLoader.dylib
undivert /var/jb/Library/Frameworks/CydiaSubstrate.framework/CydiaSubstrate
for library in libsubstrate libhooker libblackjack; do
    undivert "/var/jb/usr/lib/$library.dylib"
done
exit 0
