#!/bin/sh
set -eu
cd "$(dirname "$0")"
mkdir -p build
export TMPDIR="$PWD/build"
app="build/写入提醒.app"

compile() {
    clang -fobjc-arc -fno-modules -Wall -Wextra -Wno-unused-parameter -O2 -mmacosx-version-min=13.0 "$@"
}

case "${1:-}" in
    "") units="Sampler Monitor WriteWatch" ;;
    test) units="Sampler Monitor" ;;
    *) echo "Usage: ./build.sh [test]" >&2; exit 2 ;;
esac
for unit in $units; do
    obj="build/$unit.o"
    if [ ! -f "$obj" ] || [ "$unit.m" -nt "$obj" ] || [ Monitor.h -nt "$obj" ] || [ build.sh -nt "$obj" ]; then
        compile -c "$unit.m" -o "$obj"
    fi
done

if [ "${1:-}" = test ]; then
    for input in tests/MonitorTests.m build/Monitor.o build/Sampler.o; do
        if [ ! -x build/MonitorTests ] || [ "$input" -nt build/MonitorTests ]; then
            compile -I. tests/MonitorTests.m build/Monitor.o build/Sampler.o -framework Foundation -framework IOKit -o build/MonitorTests
            break
        fi
    done
    exec build/MonitorTests
fi

if [ -L "$app" ]; then echo "Refusing to replace a symlink: $app" >&2; exit 1; fi
if [ -e "$app" ]; then
    [ "$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")" = local.mac.WriteWatch ] || exit 1
    current=true
    for file in build/Monitor.o build/Sampler.o build/WriteWatch.o Info.plist Watch.icns; do
        if [ "$file" -nt "$app/Contents/_CodeSignature/CodeResources" ]; then current=false; fi
    done
    if "$current" && codesign --verify --strict "$app" 2>/dev/null; then
        echo "$app"
        exit 0
    fi
fi

stage="$(mktemp -d "$PWD/build/.stage.XXXXXX")"
trap 'rm -R "$stage"' EXIT
new="$stage/写入提醒.app"
mkdir -p "$new/Contents/MacOS" "$new/Contents/Resources"
cp Info.plist "$new/Contents/Info.plist"
cp Watch.icns "$new/Contents/Resources/"
compile build/WriteWatch.o build/Monitor.o build/Sampler.o -framework Cocoa -framework IOKit \
    -framework UserNotifications -o "$new/Contents/MacOS/WriteWatch"
codesign --force --sign - "$new"
codesign --verify --strict "$new"
if [ -e "$app" ]; then
    mv "$app" "$stage/previous.app"
fi
if ! mv "$new" "$app"; then
    if [ -d "$stage/previous.app" ]; then mv "$stage/previous.app" "$app"; fi
    exit 1
fi
echo "$app"
