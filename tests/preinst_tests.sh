#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
#
# Tests scripts/preinst.sh, the package's checks before it replaces ElleKit:
# the chip, the jailbreak, the tweak directory and the older Burrow's
# diversions. Each case runs a copy of the script whose /var/jb is a
# directory of its own, with stand-ins for uname and dpkg-divert.

set -u

script=$(cd "$(dirname "$0")/.." && pwd)/scripts/preinst.sh
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
stubs=$work/stubs
mkdir -p "$stubs"

# uname -m prints TEST_MODEL, and fails without it.
cat > "$stubs/uname" <<'STUB'
#!/bin/sh
[ -n "${TEST_MODEL-}" ] || exit 1
echo "$TEST_MODEL"
STUB

# dpkg-divert with a database of lines "FILE PACKAGE DIVERTED" in
# $TEST_DIVERSIONS. It does what the preinst asks of it: --listpackage FILE,
# and --package P --rename --remove FILE.
cat > "$stubs/dpkg-divert" <<'STUB'
#!/bin/sh
db=$TEST_DIVERSIONS
touch "$db"
if [ "$1" = --listpackage ]; then
    awk -v file="$2" '$1 == file { print $2 }' "$db"
    exit 0
fi
package= rename= file=
while [ "$#" -gt 0 ]; do
    case "$1" in
        --package) package=$2; shift ;;
        --rename) rename=1 ;;
        --remove) file=$2; shift ;;
    esac
    shift
done
line=$(awk -v file="$file" '$1 == file' "$db")
[ -n "$line" ] || exit 0
[ "$(echo "$line" | awk '{ print $2 }')" = "$package" ] || { echo "diverted by another package" >&2; exit 2; }
diverted=$(echo "$line" | awk '{ print $3 }')
if [ -n "$rename" ] && { [ -e "$diverted" ] || [ -L "$diverted" ]; }; then
    if [ -e "$file" ] || [ -L "$file" ]; then
        echo "rename involves overwriting $file" >&2
        exit 2
    fi
    mv "$diverted" "$file" || exit 2
fi
awk -v file="$file" '$1 != file' "$db" > "$db.new" && mv "$db.new" "$db"
STUB
chmod 0755 "$stubs/uname" "$stubs/dpkg-divert"

checks=0
failures=0
fail() {
    failures=$((failures + 1))
    echo "[preinst] $1" >&2
}
check() {
    checks=$((checks + 1))
    if ! eval "$1"; then
        fail "$2"
    fi
}

# fresh NAME: a new jailbreak root for one case, with Dopamine's marker.
# Sets jb, and the script copy to run.
fresh() {
    case_dir=$work/$1
    jb=$case_dir/var/jb
    mkdir -p "$jb/usr/lib" "$jb/Library/Frameworks/CydiaSubstrate.framework"
    touch "$jb/.installed_dopamine"
    : > "$case_dir/diversions"
    sed "s|/var/jb|$jb|g" "$script" > "$case_dir/preinst"
}

# run ACTION MODEL: runs the case's script; sets status and output.
run() {
    output=$(PATH="$stubs:$PATH" TEST_MODEL=$2 TEST_DIVERSIONS="$case_dir/diversions" sh "$case_dir/preinst" "$1" 2>&1)
    status=$?
}

# expect_model STATUS ACTION MODEL
expect_model() {
    fresh model
    run "$2" "$3"
    checks=$((checks + 1))
    if [ "$status" -ne "$1" ]; then
        fail "$2 on '$3': exit $status, expected $1: $output"
        return
    fi
    if [ "$1" -ne 0 ]; then
        checks=$((checks + 1))
        case "$output" in
            *"A12 chip or newer"*"($3)"*) ;;
            *) fail "unclear message: $output" ;;
        esac
    fi
}

# A12 and newer.
expect_model 0 install iPhone15,3
expect_model 0 install iPhone11,8
expect_model 0 install iPhone11,2
expect_model 0 upgrade iPhone17,1
expect_model 0 install iPad8,1
expect_model 0 install iPad11,6
expect_model 0 install iPad13,4
# A11 and older.
expect_model 1 install iPhone10,6
expect_model 1 install iPhone10,1
expect_model 1 install iPhone9,1
expect_model 1 install iPhone6,1
expect_model 1 upgrade iPhone10,3
expect_model 1 install iPad7,11
expect_model 1 install iPad6,3
expect_model 1 install iPad1,1
expect_model 1 install iPod9,1
# A device uname cannot name, or one that is not an iPhone, iPad or iPod.
expect_model 0 install ''
expect_model 0 install Mac14,2
# Only install and upgrade are checked.
expect_model 0 remove iPhone10,6
expect_model 0 abort-upgrade iPhone10,6
expect_model 0 configure iPhone10,6

# A jailbreak without Dopamine's marker.
fresh no-marker
rm "$jb/.installed_dopamine"
run install iPhone12,5
check '[ "$status" -eq 1 ]' "without .installed_dopamine: exit $status, expected 1"
check 'case "$output" in *".installed_dopamine"*"Nothing was installed."*) true ;; *) false ;; esac' \
    "without .installed_dopamine: unclear message: $output"
run remove iPhone12,5
check '[ "$status" -eq 0 ]' "remove without .installed_dopamine: exit $status, expected 0"

# DynamicLibraries as a directory: its files, hidden ones too, move into
# TweakInject, and the directory goes.
fresh dynamic
mkdir -p "$jb/Library/MobileSubstrate/DynamicLibraries"
echo tweak > "$jb/Library/MobileSubstrate/DynamicLibraries/Foo.dylib"
echo filter > "$jb/Library/MobileSubstrate/DynamicLibraries/Foo.plist"
echo hidden > "$jb/Library/MobileSubstrate/DynamicLibraries/.hidden"
run install iPhone12,5
check '[ "$status" -eq 0 ]' "DynamicLibraries directory: exit $status, expected 0: $output"
check '[ ! -e "$jb/Library/MobileSubstrate/DynamicLibraries" ]' "DynamicLibraries directory: still there"
check '[ "$(cat "$jb/usr/lib/TweakInject/Foo.dylib")" = tweak ]' "DynamicLibraries directory: Foo.dylib not moved"
check '[ -f "$jb/usr/lib/TweakInject/Foo.plist" ] && [ -f "$jb/usr/lib/TweakInject/.hidden" ]' \
    "DynamicLibraries directory: the filter or the hidden file not moved"

# The same name in both: nothing is lost, and the install stops.
fresh same-name
mkdir -p "$jb/Library/MobileSubstrate/DynamicLibraries" "$jb/usr/lib/TweakInject"
echo old > "$jb/Library/MobileSubstrate/DynamicLibraries/Foo.dylib"
echo new > "$jb/usr/lib/TweakInject/Foo.dylib"
run install iPhone12,5
check '[ "$status" -eq 1 ]' "same name in both: exit $status, expected 1"
check 'case "$output" in *"same name"*) true ;; *) false ;; esac' "same name in both: unclear message: $output"
check '[ "$(cat "$jb/usr/lib/TweakInject/Foo.dylib")" = new ] &&
    [ "$(cat "$jb/Library/MobileSubstrate/DynamicLibraries/Foo.dylib")" = old ]' "same name in both: a file changed"

# DynamicLibraries as ElleKit's link: left alone.
fresh dynamic-link
mkdir -p "$jb/usr/lib/TweakInject" "$jb/Library/MobileSubstrate"
ln -s "$jb/usr/lib/TweakInject" "$jb/Library/MobileSubstrate/DynamicLibraries"
run install iPhone12,5
check '[ "$status" -eq 0 ] && [ -L "$jb/Library/MobileSubstrate/DynamicLibraries" ]' \
    "DynamicLibraries link: exit $status or the link changed: $output"

# TweakInject that is not a directory.
fresh tweakinject-file
echo file > "$jb/usr/lib/TweakInject"
run install iPhone12,5
check '[ "$status" -eq 1 ]' "TweakInject is a file: exit $status, expected 1"

# The older Burrow, switched to its loader and engine while ElleKit is still
# installed: its links go, and ElleKit's files come back for the moment.
fresh diverted
mkdir -p "$jb/usr/lib/burrow"
ln -s /var/jb/usr/lib/ellekit/libinjector.dylib "$jb/usr/lib/TweakLoader.ellekit.dylib"
ln -s /var/jb/usr/lib/burrow/BurrowLoader.dylib "$jb/usr/lib/TweakLoader.dylib"
ln -s /var/jb/usr/lib/libellekit.dylib "$jb/usr/lib/libsubstrate.ellekit.dylib"
ln -s /var/jb/usr/lib/burrow/CydiaSubstrate.framework/CydiaSubstrate "$jb/usr/lib/libsubstrate.dylib"
ln -s /var/jb/usr/lib/libellekit.dylib "$jb/Library/Frameworks/CydiaSubstrate.framework/CydiaSubstrate.ellekit"
ln -s ../../../usr/lib/burrow/CydiaSubstrate.framework/CydiaSubstrate \
    "$jb/Library/Frameworks/CydiaSubstrate.framework/CydiaSubstrate"
{
    echo "$jb/usr/lib/TweakLoader.dylib com.nexusjb.burrow $jb/usr/lib/TweakLoader.ellekit.dylib"
    echo "$jb/usr/lib/libsubstrate.dylib com.nexusjb.burrow $jb/usr/lib/libsubstrate.ellekit.dylib"
    echo "$jb/Library/Frameworks/CydiaSubstrate.framework/CydiaSubstrate com.nexusjb.burrow $jb/Library/Frameworks/CydiaSubstrate.framework/CydiaSubstrate.ellekit"
} > "$case_dir/diversions"
run upgrade iPhone12,5
check '[ "$status" -eq 0 ]' "older Burrow's diversions: exit $status, expected 0: $output"
check '[ "$(readlink "$jb/usr/lib/TweakLoader.dylib")" = /var/jb/usr/lib/ellekit/libinjector.dylib ]' \
    "older Burrow's diversions: ElleKit's TweakLoader.dylib did not come back"
check '[ "$(readlink "$jb/usr/lib/libsubstrate.dylib")" = /var/jb/usr/lib/libellekit.dylib ]' \
    "older Burrow's diversions: ElleKit's libsubstrate.dylib did not come back"
check '[ "$(readlink "$jb/Library/Frameworks/CydiaSubstrate.framework/CydiaSubstrate")" = /var/jb/usr/lib/libellekit.dylib ]' \
    "older Burrow's diversions: ElleKit's CydiaSubstrate did not come back"
check '[ ! -s "$case_dir/diversions" ]' "older Burrow's diversions: some are left: $(cat "$case_dir/diversions")"

# The same after apt removed ElleKit first: only Burrow's links were left,
# and they go with the diversions.
fresh diverted-ellekit-gone
mkdir -p "$jb/usr/lib/burrow"
ln -s /var/jb/usr/lib/burrow/BurrowLoader.dylib "$jb/usr/lib/TweakLoader.dylib"
echo "$jb/usr/lib/TweakLoader.dylib com.nexusjb.burrow $jb/usr/lib/TweakLoader.ellekit.dylib" > "$case_dir/diversions"
run upgrade iPhone12,5
check '[ "$status" -eq 0 ]' "ElleKit removed first: exit $status, expected 0: $output"
check '[ ! -e "$jb/usr/lib/TweakLoader.dylib" ] && [ ! -L "$jb/usr/lib/TweakLoader.dylib" ]' \
    "ElleKit removed first: the older Burrow's link is still there"
check '[ ! -s "$case_dir/diversions" ]' "ElleKit removed first: the diversion is left"

# Another package's diversion is not touched.
fresh other-diversion
ln -s /somewhere/else "$jb/usr/lib/TweakLoader.dylib"
echo "$jb/usr/lib/TweakLoader.dylib com.example.other $jb/usr/lib/TweakLoader.other.dylib" > "$case_dir/diversions"
run install iPhone12,5
check '[ "$status" -eq 0 ] && [ "$(readlink "$jb/usr/lib/TweakLoader.dylib")" = /somewhere/else ] &&
    [ -s "$case_dir/diversions" ]' "another package's diversion: changed or failed: $output"

if [ "$failures" -ne 0 ]; then
    echo "[preinst] $failures of $checks checks failed" >&2
    exit 1
fi
echo "[preinst] $checks checks passed"
