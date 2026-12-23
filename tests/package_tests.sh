#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
#
# Tests scripts/package-burrow.sh: builds both packages from stand-in files
# and checks that they replace ElleKit.
#
#   1. The links the jailbreak and the tweaks use lead to Burrow's loader,
#      engine and tweak directory, from /var/jb on rootless and inside the
#      hidden root on RootHide.
#   2. With a real apt: installing Burrow removes ElleKit and keeps a tweak
#      that depends on mobilesubstrate; installing ElleKit removes Burrow and
#      keeps the tweak; on a jailbreak with neither, Burrow and a tweak
#      install together without ElleKit; and a tweak that needs libhooker
#      takes Burrow.
#   3. The scripts start the guard's trial and switch nothing.
#
# Needs dpkg-deb, apt and GNU realpath, as on Ubuntu. Runs without root.

set -u

here=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

checks=0
failures=0
check() {
    checks=$((checks + 1))
    if ! eval "$1"; then
        failures=$((failures + 1))
        echo "[package] not ok: $2" >&2
    fi
}

mkdir -p "$work/build"
for file in BurrowLoader.dylib CydiaSubstrate burrowd burrowctl; do
    echo "stand-in $file" > "$work/build/$file"
done
(cd "$here" && sh scripts/package-burrow.sh "$work/build" 0.1.0~test "$work/debs" rootless >/dev/null &&
    sh scripts/package-burrow.sh "$work/build" 0.1.0~test "$work/debs" roothide >/dev/null) || {
    echo "[package] the packages were not built" >&2
    exit 1
}
rootless=$work/debs/com.nexusjb.burrow_0.1.0~test_iphoneos-arm64.deb
roothide=$work/debs/com.nexusjb.burrow_0.1.0~test_iphoneos-arm64e.deb

# 1. The links, from the packages' file lists: "./path -> target".
dpkg-deb -c "$rootless" | sed -n 's|^l.* \./\(.*\) -> \(.*\)$|\1 \2|p' > "$work/rootless-links"
dpkg-deb -c "$roothide" | sed -n 's|^l.* \./\(.*\) -> \(.*\)$|\1 \2|p' > "$work/roothide-links"
# link LIST PATH: where the link at PATH leads.
link() {
    awk -v path="$2" '$1 == path { print $2 }' "$1"
}
leads() {
    [ "$(link "$work/rootless-links" "var/jb/$1")" = "/var/jb/$2" ]
}
check 'leads usr/lib/TweakLoader.dylib usr/lib/burrow/BurrowLoader.dylib' "rootless: TweakLoader.dylib leads to Burrow's loader"
check 'leads Library/Frameworks/CydiaSubstrate.framework/CydiaSubstrate usr/lib/burrow/CydiaSubstrate.framework/CydiaSubstrate' \
    "rootless: CydiaSubstrate leads to Burrow's engine"
for library in libsubstrate libhooker libblackjack; do
    check 'leads "usr/lib/$library.dylib" usr/lib/burrow/CydiaSubstrate.framework/CydiaSubstrate' \
        "rootless: $library.dylib leads to Burrow's engine"
done
check 'leads Library/MobileSubstrate/DynamicLibraries usr/lib/TweakInject' "rootless: DynamicLibraries leads to TweakInject"
check 'dpkg-deb -c "$rootless" | grep -q " ./var/jb/usr/lib/TweakInject/$"' "rootless: the package has TweakInject"
# On RootHide every link is relative and leads to its file inside the hidden
# root, which is / here.
resolves() {
    target=$(link "$work/roothide-links" "$1")
    case "$target" in /*) return 1 ;; esac
    [ "$(realpath -m "/$(dirname "$1")/$target")" = "/$2" ]
}
check 'resolves usr/lib/TweakLoader.dylib usr/lib/burrow/BurrowLoader.dylib' \
    "RootHide: TweakLoader.dylib leads to Burrow's loader"
check 'resolves Library/Frameworks/CydiaSubstrate.framework/CydiaSubstrate usr/lib/burrow/CydiaSubstrate.framework/CydiaSubstrate' \
    "RootHide: CydiaSubstrate leads to Burrow's engine"
for library in libsubstrate libhooker libblackjack; do
    check 'resolves "usr/lib/$library.dylib" usr/lib/burrow/CydiaSubstrate.framework/CydiaSubstrate' \
        "RootHide: $library.dylib leads to Burrow's engine"
done
check 'resolves Library/MobileSubstrate/DynamicLibraries usr/lib/TweakInject' "RootHide: DynamicLibraries leads to TweakInject"
check '! dpkg-deb -c "$roothide" | grep -q /var/jb' "RootHide: no file under /var/jb"

# 3. The scripts.
dpkg-deb -e "$rootless" "$work/rootless-control"
dpkg-deb -e "$roothide" "$work/roothide-control"
check 'grep -q "/var/jb/usr/bin/burrowctl trial" "$work/rootless-control/postinst"' "rootless: postinst starts the trial"
check 'grep -q "^ */usr/bin/burrowctl trial" "$work/roothide-control/postinst"' "RootHide: postinst starts the trial"
check '! grep -Eq "burrowctl (loader|engine)|dpkg-divert --add" "$work/rootless-control/"*' "the scripts switch nothing"
check '! grep -q /var/jb "$work/roothide-control/"*' "RootHide: no script names /var/jb"
check 'grep -q "installed_dopamine" "$work/rootless-control/preinst"' "the preinst checks the jailbreak"

# 2. apt. A source with ElleKit, as its package declares itself, and tweaks;
# the dpkg status of each case; and Burrow's package file.
mkdir -p "$work/repo"
cat > "$work/repo/Packages" <<'PACKAGES'
Package: ellekit
Version: 1.2
Architecture: iphoneos-arm64
Conflicts: com.ex.substitute, org.coolstar.libhooker, science.xnu.substitute, mobilesubstrate, com.saurik.substrate.safemode
Replaces: com.ex.libsubstitute, org.coolstar.libhooker, mobilesubstrate
Provides: mobilesubstrate (= 99), org.coolstar.libhooker (= 1.6.9)
Filename: ./ellekit.deb
Size: 1
Description: Test.

Package: com.example.tweak
Version: 1.0
Architecture: iphoneos-arm64
Depends: mobilesubstrate (>= 0.9.5000), firmware (>= 15.0)
Filename: ./tweak.deb
Size: 1
Description: Test.

Package: com.example.libhooker-tweak
Version: 1.0
Architecture: iphoneos-arm64
Depends: org.coolstar.libhooker (>= 1.4.0)
Filename: ./lh.deb
Size: 1
Description: Test.

PACKAGES
installed() {
    printf 'Package: %s\nStatus: install ok installed\nVersion: %s\nArchitecture: iphoneos-arm64\n%sDescription: Test.\n\n' "$1" "$2" "${3:-}"
}
firmware=$(installed firmware 16.3.1)
tweak=$(installed com.example.tweak 1.0 'Depends: mobilesubstrate (>= 0.9.5000), firmware (>= 15.0)
')
ellekit=$(installed ellekit 1.2 'Conflicts: com.ex.substitute, org.coolstar.libhooker, science.xnu.substitute, mobilesubstrate, com.saurik.substrate.safemode
Replaces: com.ex.libsubstitute, org.coolstar.libhooker, mobilesubstrate
Provides: mobilesubstrate (= 99), org.coolstar.libhooker (= 1.6.9)
')
burrow=$(installed com.nexusjb.burrow 0.1.0~test "$(dpkg-deb -f "$rootless" Depends Provides Conflicts Replaces)
")

# state NAME STATUS...: an apt state whose dpkg status holds the stanzas.
state() {
    root=$work/apt-$1
    shift
    mkdir -p "$root/etc/apt/apt.conf.d" "$root/etc/apt/preferences.d" "$root/etc/apt/sources.list.d" \
        "$root/var/lib/apt/lists/partial" "$root/var/cache/apt/archives/partial" "$root/var/lib/dpkg"
    for stanza in "$@"; do
        printf '%s\n\n' "$stanza"
    done > "$root/var/lib/dpkg/status"
    printf 'deb [trusted=yes] file:%s ./\n' "$work/repo" > "$root/etc/apt/sources.list"
    cat > "$root/apt.conf" <<CONF
Dir "$root/";
Dir::State::status "$root/var/lib/dpkg/status";
Debug::NoLocking "true";
APT::Architecture "iphoneos-arm64";
APT::Architectures { "iphoneos-arm64"; };
APT::Sandbox::User "$(id -un)";
Acquire::Languages "none";
CONF
    APT_CONFIG=$root/apt.conf apt-get update -q=1 > "$work/out" 2>&1
}
# plan ARGUMENTS...: apt-get -s in the last state; its plan is in $work/out.
plan() {
    APT_CONFIG=$root/apt.conf apt-get -s -q=1 "$@" > "$work/out" 2>&1
}
planned() {
    grep -q "^$1 $2 " "$work/out" || grep -q "^$1 $2\$" "$work/out"
}

state with-ellekit "$firmware" "$ellekit" "$tweak"
plan install "$rootless"
check 'planned Inst com.nexusjb.burrow && planned Remv ellekit && ! planned Remv com.example.tweak' \
    "installing Burrow removes ElleKit and keeps the tweak: $(cat "$work/out")"

state with-burrow "$firmware" "$burrow" "$tweak"
plan install ellekit
check 'planned Inst ellekit && planned Remv com.nexusjb.burrow && ! planned Remv com.example.tweak' \
    "installing ElleKit removes Burrow and keeps the tweak: $(cat "$work/out")"
plan install com.example.libhooker-tweak
check 'planned Inst com.example.libhooker-tweak && ! planned Inst ellekit' \
    "a tweak that needs libhooker takes Burrow: $(cat "$work/out")"

state neither "$firmware"
plan install "$rootless" com.example.tweak
check 'planned Inst com.nexusjb.burrow && planned Inst com.example.tweak && ! planned Inst ellekit' \
    "Burrow and a tweak install together without ElleKit: $(cat "$work/out")"

if [ "$failures" -ne 0 ]; then
    echo "[package] $failures of $checks checks failed" >&2
    exit 1
fi
echo "[package] $checks checks passed"
