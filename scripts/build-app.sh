#!/bin/sh
# Builds dist/macWinBoat.app for Apple silicon and Intel Macs with macOS 14
# Sonoma or newer. It holds its own QEMU, swtpm, FreeRDP and Samba for each
# kind of Mac, downloaded as Homebrew's prebuilt packages, so it runs without
# Homebrew. Building needs only Xcode's command line tools and Python 3.
#
#   scripts/build-app.sh            both kinds of Mac (about 600 MB)
#   scripts/build-app.sh arm        Apple silicon only
#   scripts/build-app.sh intel      Intel only
set -eu
cd "$(dirname "$0")/.."
KINDS=${1:-"arm intel"}
WORK=.build/app-deps
mkdir -p dist "$WORK"
rm -rf dist/macWinBoat.app
BINARIES="" BRIDGES="" PREFIXES=""
for kind in $KINDS; do
    case $kind in arm) arch=arm64 ;; intel) arch=x86_64 ;; *) echo "unknown kind: $kind" >&2; exit 2 ;; esac
    python3 -I scripts/fetch-bottles.py "$kind" "$WORK/$kind"
    MWB_DEPS="$PWD/$WORK/$kind" swift build -c release --triple "$arch-apple-macosx14.0" --scratch-path ".build/app-$kind"
    BINARIES="$BINARIES .build/app-$kind/release/macwinboat"
    cp ".build/app-$kind/release/libDockBridge.dylib" "$WORK/DockBridge-$kind.dylib"
    BRIDGES="$BRIDGES $WORK/DockBridge-$kind.dylib"
    PREFIXES="$PREFIXES $WORK/$kind"
done
first=$(echo $KINDS | cut -d' ' -f1)
".build/app-$first/release/macwinboat" bundle-app dist >/dev/null
A=dist/macWinBoat.app/Contents
for kind in $KINDS; do
    python3 -I scripts/bundle-tools.py dist/macWinBoat.app "$kind" "$WORK/$kind" "$WORK/DockBridge-$kind.dylib"
done
lipo -create $BINARIES -output "$A/MacOS/macWinBoat"
lipo -create $BRIDGES -output "$A/Frameworks/libDockBridge.dylib"
python3 -I scripts/licenses.py dist/macWinBoat.app $PREFIXES
codesign --force --sign - "$A/Frameworks/libDockBridge.dylib"
codesign --force --sign - dist/macWinBoat.app
codesign --verify --deep --strict dist/macWinBoat.app
echo "Built dist/macWinBoat.app for $KINDS ($(du -sh dist/macWinBoat.app | cut -f1))"
