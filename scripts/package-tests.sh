#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
#
# Packages the iOS test programs as a .deb, for running the tests on a
# jailbroken device, rootless (iphoneos-arm64) or RootHide (iphoneos-arm64e):
#
#   scripts/package-tests.sh <build-dir> <version> <out-dir> <universal-dir> [rootless|roothide]
#
# <build-dir> holds one directory per architecture (arm64 and arm64e), each
# with the signed test programs, Burrow built as CydiaSubstrate.framework and
# the loader tests in loader/, and the sample tweak BurrowSampleTweak.dylib.
# <universal-dir> holds the crash probe and its tweak, which go into the
# system's tweak directory with a filter for the probe only.
# After installing the package, run "burrow-tests" in a terminal, or
# "burrow-tests probe" to check burrowd from the Burrow package.

set -eu

if [ "$#" -ne 4 ] && [ "$#" -ne 5 ]; then
    echo "usage: $0 <build-dir> <version> <out-dir> <universal-dir> [rootless|roothide]" >&2
    exit 2
fi

build=$1
version=$2
out=$3
universal=$4
scheme=${5:-rootless}
package=com.nexusjb.burrow-tests
# jb: the jailbreak root as the jailbreak's shell names it. On RootHide the
# shell sees the hidden root as /, while the test programs see the real
# file system, so the script hands them paths through RootHide's jbroot
# command.
case "$scheme" in
    rootless)
        architecture=iphoneos-arm64
        jb=/var/jb
        real="printf %s"
        ;;
    roothide)
        architecture=iphoneos-arm64e
        jb=
        real=jbroot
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
architectures="arm64 arm64e"
programs="hook-tests memory-tests relocation-tests objc-tests substrate-tests frameworks/CydiaSubstrate.framework/CydiaSubstrate loader/loader-tests"
for arch in $architectures; do
    for program in $programs; do
        if [ ! -f "$build/$arch/$program" ]; then
            echo "missing program: $build/$arch/$program" >&2
            exit 1
        fi
    done
done
if [ ! -f "$build/BurrowSampleTweak.dylib" ]; then
    echo "missing sample tweak: $build/BurrowSampleTweak.dylib" >&2
    exit 1
fi

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
chmod 0755 "$stage"

libexec="$stage$jb/usr/libexec/burrow-tests"
mkdir -p "$stage$jb/usr/bin" "$stage/DEBIAN"
for arch in $architectures; do
    for program in $programs; do
        mkdir -p "$(dirname "$libexec/$arch/$program")"
        cp "$build/$arch/$program" "$libexec/$arch/$program"
        chmod 0755 "$libexec/$arch/$program"
    done
    # The rest of the loader test set: the loader, test tweaks and targets.
    cp -R "$build/$arch/loader/." "$libexec/$arch/loader/"
done
cp "$build/BurrowSampleTweak.dylib" "$libexec/BurrowSampleTweak.dylib"
chmod 0755 "$libexec/BurrowSampleTweak.dylib"
install -m 0755 "$universal/burrow-crash-probe" "$libexec/burrow-crash-probe"
mkdir -p "$stage$jb/usr/lib/TweakInject"
install -m 0755 "$universal/BurrowCrashProbe.dylib" "$stage$jb/usr/lib/TweakInject/BurrowCrashProbe.dylib"
install -m 0644 tests/safemode/probe/BurrowCrashProbe.plist "$stage$jb/usr/lib/TweakInject/BurrowCrashProbe.plist"
install -m 0755 "$universal/burrow-springboard-crash" "$libexec/burrow-springboard-crash"
install -m 0755 "$universal/BurrowSpringBoardProbe.dylib" "$stage$jb/usr/lib/TweakInject/BurrowSpringBoardProbe.dylib"
install -m 0644 tests/safemode/springboard/BurrowSpringBoardProbe.plist \
    "$stage$jb/usr/lib/TweakInject/BurrowSpringBoardProbe.plist"

# The scenario benchmark (docs/scenarios.md): the scenario programs, the
# runner built for this scheme, and the scenario tweaks as packages of their
# own, which "burrow-tests scenarios" installs.
scenarios="$universal/scenarios"
case "$scheme" in
    rootless) runner="$scenarios/burrow-scenarios" ;;
    roothide) runner="$scenarios/burrow-scenarios-roothide" ;;
esac
if [ ! -f "$runner" ]; then
    echo "missing scenario runner: $runner" >&2
    exit 1
fi
mkdir -p "$libexec/scenarios/programs"
for program in "$scenarios"/programs/scenario-*; do
    install -m 0755 "$program" "$libexec/scenarios/programs/$(basename "$program")"
done
install -m 0755 "$runner" "$libexec/scenarios/burrow-scenarios"
scripts/package-scenarios.sh "$scenarios" "$version" "$libexec/scenarios/packages" "$scheme"

# @JB@, @REAL@ and @SCHEME@ are filled in below.
cat > "$stage/burrow-tests" <<'SCRIPT'
#!@JB@/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Runs Burrow's tests on this device, built for arm64 and for arm64e.
# "burrow-tests probe" checks burrowd instead (with sudo, it can run again
# after Safe Mode turned the probe off), and "sudo burrow-tests springboard"
# checks Safe Mode in SpringBoard. "sudo burrow-tests scenarios" runs the
# scenario benchmark (see Burrow's docs/scenarios.md).
if [ "${1:-}" = springboard ]; then
    if [ "$(id -u)" != 0 ]; then
        echo "It crashes SpringBoard on purpose, so it needs root: sudo burrow-tests springboard"
        exit 1
    fi
    if ! command -v burrowctl >/dev/null 2>&1; then
        echo "Install the Burrow package (com.nexusjb.burrow) first."
        exit 1
    fi
    if ! burrowctl status | grep -Eq '^Tweak loader: +Burrow$'; then
        echo "Safe Mode works with Burrow's loader only: sudo burrowctl loader burrow, then restart SpringBoard."
        exit 1
    fi
    if ! burrowctl loaded SpringBoard | grep -q BurrowSpringBoardProbe; then
        echo "SpringBoard has not loaded the probe tweak, BurrowSpringBoardProbe."
        echo "After installing burrow-tests, restart SpringBoard. If Safe Mode turned the"
        echo "probe off, turn it back on in Codling (System, Burrow, Turned Off by Safe"
        echo "Mode) and restart SpringBoard."
        exit 1
    fi
    armed=@JB@/usr/lib/TweakInject/BurrowSpringBoardProbe.armed
    touch "$armed"
    @JB@/usr/libexec/burrow-tests/burrow-springboard-crash
    posted=$?
    sleep 3
    rm -f "$armed"
    [ "$posted" = 0 ] || exit 1
    echo "SpringBoard crashes in about two seconds, in BurrowSpringBoardProbe."
    echo "Safe Mode acts only when the same crash comes 3 times within 10 minutes:"
    echo "run this command again each time SpringBoard has restarted, 3 times in all."
    echo "After the third, Safe Mode should turn the probe off in SpringBoard only."
    echo "Then see Codling (System, Burrow) or run: burrowctl events"
    exit 0
fi
if [ "${1:-}" = scenarios ]; then
    if [ "$(id -u)" != 0 ]; then
        echo "It installs test tweaks and turns them back on, so it needs root: sudo burrow-tests scenarios"
        exit 1
    fi
    scenarios=@JB@/usr/libexec/burrow-tests/scenarios
    if [ "${2:-}" = remove ]; then
        # The shell alone reads dpkg's answers: some jailbreaks, such as
        # Dopamine on iOS 26, come without awk.
        installed_scenarios() {
            dpkg-query -W -f '${Status} ${Package}\n' 'com.nexusjb.scenario.*' 2>/dev/null |
                while read -r want flag status package; do
                    if [ "$status" = installed ]; then
                        echo "$package"
                    fi
                done
        }
        installed=$(installed_scenarios)
        for package in $installed; do
            for path in $(dpkg -L "$package"); do
                case "$path" in
                */TweakInject/*.dylib)
                    tweak=${path##*/}
                    burrowctl enable "${tweak%.dylib}" >/dev/null 2>&1
                    ;;
                esac
            done
        done
        [ -z "$installed" ] || dpkg -r $installed
        left=$(installed_scenarios)
        if [ -n "$left" ]; then
            echo "These scenario tweaks are still installed:" $left
            exit 1
        fi
        # After a run that was stopped before its end, the crash log is
        # still the benchmark's: put back the copy made before it.
        "$scenarios/burrow-scenarios" --restore-crash-log || exit 1
        echo "The scenario tweaks are removed."
        exit 0
    fi
    if ! command -v burrowctl >/dev/null 2>&1; then
        echo "Install the Burrow package (com.nexusjb.burrow) first."
        exit 1
    fi
    if ! burrowctl status | grep -Eq '^Tweak loader: +Burrow$'; then
        echo "Safe Mode works with Burrow's loader only: sudo burrowctl loader burrow, then restart SpringBoard."
        exit 1
    fi
    echo "Installing the scenario tweaks..."
    if ! dpkg -i "$scenarios"/packages/*.deb >/dev/null; then
        echo "The scenario tweaks did not install."
        exit 1
    fi
    echo "Running 13 scenarios, each until it stops crashing. This takes about 10 minutes."
    BURROW_VERSION=$(dpkg-query -W -f '${Version}' com.nexusjb.burrow 2>/dev/null)
    export BURROW_VERSION
    details=/var/mobile/Documents/burrow-scenarios-$(date +%Y%m%d-%H%M).json
    "$scenarios/burrow-scenarios" "$(@REAL@ "$scenarios/programs")" "$details"
    status=$?
    echo "To remove the scenario tweaks: sudo burrow-tests scenarios remove"
    exit $status
fi
if [ "${1:-}" = probe ]; then
    if ! command -v burrowctl >/dev/null 2>&1; then
        echo "Install the Burrow package (com.nexusjb.burrow) first."
        exit 1
    fi
    # Safe Mode turns the probe tweak off in burrow-crash-probe when the
    # same crash comes three times, as it should. Run as root, the command
    # turns it back on first, so that it can run again.
    if [ "$(id -u)" = 0 ]; then
        burrowctl enable BurrowCrashProbe burrow-crash-probe >/dev/null 2>&1
    fi
    turned_off='turned off BurrowCrashProbe in burrow-crash-probe'
    before_events=$(burrowctl events | grep -c "$turned_off")
    crash=1
    while [ "$crash" -le 3 ]; do
        # The whole log: two crashes in the same minute read the same.
        before=$(burrowctl crashes 50)
        echo "Crashing burrow-crash-probe on purpose ($crash of 3)..."
        @JB@/usr/libexec/burrow-tests/burrow-crash-probe
        if [ $? = 1 ]; then
            # The program ran to its end: no tweak loader loaded the probe.
            echo "Probe: the probe tweak did not load, so nothing crashed. If an earlier run passed,"
            echo "Safe Mode turned it off in burrow-crash-probe, as it should; run the probe with sudo,"
            echo "which turns it back on first: sudo burrow-tests probe"
            exit 1
        fi
        logged=no
        i=0
        while [ "$i" -lt 30 ]; do
            sleep 2
            log=$(burrowctl crashes 50)
            latest=$(printf '%s\n' "$log" | head -n 1)
            if [ "$log" != "$before" ] && printf '%s\n' "$latest" | grep -q BurrowCrashProbe; then
                echo "$latest"
                logged=yes
                break
            fi
            i=$((i + 1))
        done
        if [ "$logged" = no ]; then
            echo "Probe: burrowd did not log the crash within 60 seconds"
            burrowctl status
            exit 1
        fi
        crash=$((crash + 1))
    done
    echo "Probe: burrowd logged the 3 crashes, each pointing to the probe tweak"
    if ! burrowctl status | grep -Eq '^Tweak loader: +Burrow$'; then
        echo "Probe: Safe Mode works with Burrow's loader only, so it was not checked"
        exit 0
    fi
    i=0
    while [ "$i" -lt 15 ]; do
        if [ "$(burrowctl events | grep -c "$turned_off")" -gt "$before_events" ]; then
            burrowctl events | grep "$turned_off" | tail -n 1
            echo "Probe: Safe Mode turned the probe tweak off after the third crash"
            exit 0
        fi
        sleep 2
        i=$((i + 1))
    done
    echo "Probe: Safe Mode did not turn the probe tweak off within 30 seconds"
    burrowctl events | tail -n 3
    exit 1
fi
failed=0
total=0
run() {
    total=$((total + 1))
    "$@" || failed=$((failed + 1))
}
# A path as the test programs and dyld see it.
real() {
    @REAL@ "$1"
}
libexec=@JB@/usr/libexec/burrow-tests
if [ @SCHEME@ = roothide ]; then
    # For the Safe Mode tests: RootHide's dpkg-divert sees the hidden root
    # as / and the rest of the file system under /rootfs, and PATH names
    # directories in the hidden root.
    export BURROW_TEST_TOOLS_ROOTFS=/rootfs
    if divert=$(command -v dpkg-divert); then
        BURROW_TEST_DPKG_DIVERT=$(real "$divert")
        export BURROW_TEST_DPKG_DIVERT
    fi
fi
uname -m
for arch in arm64 arm64e; do
    dir=$libexec/$arch
    on_disk=$(real "$dir")
    echo "== $arch"
    run "$dir/relocation-tests"
    for mode in direct island adrp abs adrp-far abs-far; do
        run "$dir/hook-tests" "$mode"
    done
    run "$dir/memory-tests"
    run "$dir/objc-tests"
    # The sample tweak's CydiaSubstrate.framework resolves to Burrow.
    export DYLD_FRAMEWORK_PATH="$on_disk/frameworks"
    # ElleKit's MSFindSymbol is what Burrow's is compared with.
    if [ -e @JB@/usr/lib/libellekit.dylib ]; then
        run "$dir/substrate-tests" "$(real "$libexec/BurrowSampleTweak.dylib")" \
            "$on_disk/frameworks/CydiaSubstrate.framework/CydiaSubstrate" "$(real @JB@/usr/lib/libellekit.dylib)"
    else
        run "$dir/substrate-tests" "$(real "$libexec/BurrowSampleTweak.dylib")" \
            "$on_disk/frameworks/CydiaSubstrate.framework/CydiaSubstrate"
    fi
    unset DYLD_FRAMEWORK_PATH
    run "$dir/loader/loader-tests" "$on_disk/loader"
    # Crashes a test program on purpose and reads the crash reports.
    run "$dir/loader/safemode-tests" "$on_disk/loader"
done
if [ "$failed" -eq 0 ]; then
    echo "Burrow tests: all passed"
else
    echo "Burrow tests: $failed of $total programs failed"
    exit 1
fi
SCRIPT
sed -e "s|@JB@|$jb|g" -e "s|@REAL@|$real|g" -e "s|@SCHEME@|$scheme|g" "$stage/burrow-tests" > "$stage$jb/usr/bin/burrow-tests"
rm "$stage/burrow-tests"
chmod 0755 "$stage$jb/usr/bin/burrow-tests"

cat > "$stage/DEBIAN/control" <<CONTROL
Package: $package
Name: Burrow Tests
Version: $version
Architecture: $architecture
Section: Development
Maintainer: Ultra Team
Author: Ultra Team
Homepage: https://github.com/Nexus-jb/burrow
Description: Test programs for the Burrow hooking engine
 For testing Burrow on a device. Run burrow-tests in a terminal to check
 that Burrow can hook functions on this device.
CONTROL

mkdir -p "$out"
deb="$out/${package}_${version}_${architecture}.deb"
dpkg-deb -Zxz --root-owner-group --build "$stage" "$deb" >/dev/null
echo "$deb"
