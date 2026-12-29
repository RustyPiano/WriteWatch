#!/bin/sh
# 用法：./Recorder/build.sh [test|live]
set -eu
cd "$(dirname "$0")/.."
mkdir -p build
export TMPDIR="$PWD/build"
app="build/写入记录.app"
core="Monitor.m Sampler.m Recorder/Books.m Recorder/Files.m Recorder/Report.m"

compile() {
    clang -fobjc-arc -fno-modules -Wall -Wextra -Wno-unused-parameter -O2 -mmacosx-version-min=13.0 -I. -IRecorder "$@"
}
# 顶层目录变量只含固定文件名，分词是有意的
case "${1:-}" in
    test)
        compile -fsanitize=address,undefined -g tests/RecorderTests.m $core -framework Foundation -framework IOKit -o build/RecorderTests
        exec build/RecorderTests ;;
    live)
        compile tests/RecorderLive.m $core Recorder/Engine.m -framework Cocoa -framework IOKit -o build/RecorderLive
        exec build/RecorderLive ;;
    "") ;;
    *) echo "Usage: ./Recorder/build.sh [test|live]" >&2; exit 2 ;;
esac

if [ -L "$app" ]; then echo "Refusing to replace a symlink: $app" >&2; exit 1; fi
if [ -e "$app" ]; then
    [ "$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")" = local.mac.WriteWatch.Recorder ] || exit 1
fi
stage="$(mktemp -d "$PWD/build/.recorder.XXXXXX")"
trap 'rm -R "$stage"' EXIT
new="$stage/写入记录.app"
mkdir -p "$new/Contents/MacOS" "$new/Contents/Resources"
cp Recorder/Info.plist "$new/Contents/Info.plist"
cp Watch.icns "$new/Contents/Resources/"
compile Recorder/RecorderApp.m Recorder/Engine.m $core -framework Cocoa -framework IOKit -framework ServiceManagement \
    -o "$new/Contents/MacOS/WriteWatchRecorder"
codesign --force --sign - "$new"
codesign --verify --strict "$new"
if [ -e "$app" ]; then mv "$app" "$stage/previous.app"; fi
if ! mv "$new" "$app"; then
    if [ -d "$stage/previous.app" ]; then mv "$stage/previous.app" "$app"; fi
    exit 1
fi
echo "$app"
