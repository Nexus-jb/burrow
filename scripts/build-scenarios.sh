#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
#
# Builds the scenario benchmark (docs/scenarios.md) into one directory:
#
#   scripts/build-scenarios.sh <out-dir> <macos|ios> <compiler> [flags...]
#
# The directory gets:
#   programs/             the scenario program once per scenario, as
#                         scenario-<scenario>, and packages.txt
#   ScenarioInject/       the scenario tweaks, each with a filter for every
#                         scenario program
#   libScenarioKit.dylib  ScenarioKit's library, beside ScenarioInject/
#   burrow-scenarios      the runner; for ios also burrow-scenarios-roothide,
#                         which finds RootHide's hidden root
#
# On macOS the tests run it with the test loader:
#
#   burrow-scenarios --test <out-dir>/programs <loader> <out-dir>/ScenarioInject <scratch>
#
# For ios, every binary is signed with ldid (set LDID to override).

set -eu

if [ "$#" -lt 3 ]; then
    echo "usage: $0 <out-dir> <macos|ios> <compiler> [flags...]" >&2
    exit 2
fi
out=$1
platform=$2
shift 2
case "$platform" in
    macos | ios) ;;
    *)
        echo "unknown platform: $platform" >&2
        exit 2
        ;;
esac

warnings="-Wall -Wextra -Werror -Wshadow -Wstrict-prototypes -Wmissing-prototypes"
ldid=${LDID:-ldid}
scenarios="own-crash exception load-crash suite library shared-hook combination late-crash flaky other-tweak
shared-hook-argument host-bug host-broken-object"

# sign <file> [entitlements]
sign() {
    if [ "$platform" = ios ]; then
        if [ "$#" -eq 2 ]; then
            "$ldid" "-S$2" "$1"
        else
            "$ldid" -S "$1"
        fi
    fi
}

rm -rf "$out"
mkdir -p "$out/programs" "$out/ScenarioInject"

# The program, without ARC (see its source), once per scenario.
# shellcheck disable=SC2086 # $warnings holds several flags.
"$@" $warnings -O2 -g -fno-objc-arc tests/scenarios/host.m -o "$out/scenario" -framework Foundation
sign "$out/scenario" tests/ios.entitlements
for scenario in $scenarios; do
    cp "$out/scenario" "$out/programs/scenario-$scenario"
done
rm "$out/scenario"
cp tests/scenarios/packages.txt "$out/programs/packages.txt"

# shellcheck disable=SC2086
"$@" $warnings -std=gnu11 -O2 -g -dynamiclib -install_name @rpath/libScenarioKit.dylib tests/scenarios/kit.c \
    -o "$out/libScenarioKit.dylib"
sign "$out/libScenarioKit.dylib"

# The filter every scenario tweak shares.
filter="$out/filter.plist"
{
    echo '<?xml version="1.0" encoding="UTF-8"?>'
    echo '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">'
    echo '<plist version="1.0">'
    echo '<dict>'
    echo '	<key>Filter</key>'
    echo '	<dict>'
    echo '		<key>Executables</key>'
    echo '		<array>'
    for scenario in $scenarios; do
        echo "			<string>scenario-$scenario</string>"
    done
    echo '		</array>'
    echo '	</dict>'
    echo '</dict>'
    echo '</plist>'
} > "$filter"

# Each tweak named in packages.txt, built with TWEAK set to its name in
# capitals: ScenarioOwnCrash is built with -DTWEAK=OWN_CRASH.
tweaks=$(grep -v '^#' tests/scenarios/packages.txt | cut -d ' ' -f 2- | tr ' ' '\n' | grep '^Scenario')
for tweak in $tweaks; do
    macro=$(printf '%s\n' "${tweak#Scenario}" | sed 's/\([a-z]\)\([A-Z]\)/\1_\2/g' | tr '[:lower:]' '[:upper:]')
    library=
    if [ "$tweak" = ScenarioKit ]; then
        library="-L$out -lScenarioKit -Wl,-rpath,@loader_path/.."
    fi
    # shellcheck disable=SC2086
    "$@" $warnings -std=gnu11 -O2 -g -dynamiclib -DTWEAK="$macro" -install_name "@rpath/$tweak.dylib" \
        tests/scenarios/tweak.c -o "$out/ScenarioInject/$tweak.dylib" -lobjc $library
    sign "$out/ScenarioInject/$tweak.dylib"
    cp "$filter" "$out/ScenarioInject/$tweak.plist"
done
rm "$filter"

service="safemode/crash_report.m safemode/crash_analysis.m safemode/safe_mode.m safemode/crash_log.m
safemode/crash_json.m safemode/packages.m safemode/service.m safemode/tweak_filters.m daemon/state.m daemon/switch.m
daemon/inspect.m src/jbroot.c"
# shellcheck disable=SC2086
"$@" $warnings -std=gnu11 -O2 -g -fobjc-arc -Iinclude -Isrc -Isafemode -Idaemon tests/scenarios/runner.m $service \
    -o "$out/burrow-scenarios" -framework Foundation
sign "$out/burrow-scenarios" daemon/burrowd.entitlements
if [ "$platform" = ios ]; then
    # shellcheck disable=SC2086
    "$@" $warnings -std=gnu11 -O2 -g -fobjc-arc -DBURROW_ROOTHIDE -Iinclude -Isrc -Isafemode -Idaemon \
        tests/scenarios/runner.m $service -o "$out/burrow-scenarios-roothide" -framework Foundation
    sign "$out/burrow-scenarios-roothide" daemon/burrowd.entitlements
fi
# Debug symbols clang leaves beside each binary it links.
find "$out" -name '*.dSYM' -prune -exec rm -rf {} +
