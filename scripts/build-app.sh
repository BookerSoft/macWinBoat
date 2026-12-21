#!/bin/sh
# Builds macWinBoat for Macs with macOS 14 Sonoma or newer, with its own QEMU,
# swtpm, FreeRDP and Samba, downloaded as Homebrew's prebuilt packages, so it
# runs without Homebrew. Building needs only Xcode's command line tools and
# Python 3.
#
#   scripts/build-app.sh             two apps: dist/macWinBoat-AppleSilicon.app
#                                    and dist/macWinBoat-Intel.app (default)
#   scripts/build-app.sh arm         Apple silicon only
#   scripts/build-app.sh intel       Intel only
#   scripts/build-app.sh universal   one app for both, dist/macWinBoat.app
set -eu
cd "$(dirname "$0")/.."
WHAT=${1:-"arm intel"}
WORK=.build/app-deps
mkdir -p dist "$WORK"

prepare() { # kind -> fetches packages and builds macWinBoat for that kind of Mac
    case $1 in arm) arch=arm64 ;; intel) arch=x86_64 ;; *) echo "unknown kind: $1" >&2; exit 2 ;; esac
    # QEMU 11.1 got stuck on a Mac mini 2018; Intel Macs keep QEMU 10.0.
    pins=""; [ "$1" = intel ] && pins="qemu=10.0.3"
    python3 -I scripts/fetch-bottles.py "$1" "$WORK/$1" $pins
    # FreeRDP from source: the bottles are too old for /app:command-pipe.
    sh scripts/build-freerdp.sh "$1" "$WORK/$1"
    MWB_DEPS="$PWD/$WORK/$1" swift build -c release --triple "$arch-apple-macosx14.0" --scratch-path ".build/app-$1"
    cp ".build/app-$1/release/libDockBridge.dylib" "$WORK/DockBridge-$1.dylib"
}

assemble() { # app name, kinds...
    name=$1; shift
    app="dist/$name.app"
    rm -rf "$app" dist/macWinBoat.app.tmp
    mkdir dist/macWinBoat.app.tmp
    ".build/app-$1/release/macwinboat" bundle-app dist/macWinBoat.app.tmp >/dev/null
    mv dist/macWinBoat.app.tmp/macWinBoat.app "$app"; rmdir dist/macWinBoat.app.tmp
    binaries="" bridges="" prefixes=""
    for kind in "$@"; do
        python3 -I scripts/bundle-tools.py "$app" "$kind" "$WORK/$kind" "$WORK/DockBridge-$kind.dylib"
        binaries="$binaries .build/app-$kind/release/macwinboat"
        bridges="$bridges $WORK/DockBridge-$kind.dylib"
        prefixes="$prefixes $WORK/$kind"
    done
    lipo -create $binaries -output "$app/Contents/MacOS/macWinBoat"
    lipo -create $bridges -output "$app/Contents/Frameworks/libDockBridge.dylib"
    python3 -I scripts/licenses.py "$app" $prefixes
    codesign --force --sign - "$app/Contents/Frameworks/libDockBridge.dylib"
    codesign --force --sign - "$app"
    codesign --verify --deep --strict "$app"
    # A zip to copy to other Macs: copying the app while it is being rebuilt,
    # or with a tool that drops links, leaves it broken.
    rm -f "dist/$name.zip"
    ditto -c -k --keepParent "$app" "dist/$name.zip.tmp" && mv "dist/$name.zip.tmp" "dist/$name.zip"
    echo "Built $app ($(du -sh "$app" | cut -f1)) and dist/$name.zip ($(du -sh "dist/$name.zip" | cut -f1))"
}

case $WHAT in
    universal) prepare arm; prepare intel; assemble macWinBoat arm intel ;;
    *)
        for kind in $WHAT; do
            prepare "$kind"
            case $kind in arm) assemble macWinBoat-AppleSilicon arm ;; intel) assemble macWinBoat-Intel intel ;; esac
        done ;;
esac
