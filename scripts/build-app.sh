#!/bin/sh
# Builds dist/macWinBoat.app: macWinBoat with its own QEMU, swtpm, FreeRDP and
# Samba, so it runs without Homebrew. Building needs them from Homebrew:
#   brew install qemu swtpm freerdp samba
set -eu
cd "$(dirname "$0")/.."
swift build -c release
mkdir -p dist
rm -rf dist/macWinBoat.app
.build/release/macwinboat bundle-app dist >/dev/null
python3 -I scripts/bundle-tools.py dist/macWinBoat.app
python3 -I scripts/licenses.py dist/macWinBoat.app
codesign --force --sign - dist/macWinBoat.app
codesign --verify --deep --strict dist/macWinBoat.app
echo "Built dist/macWinBoat.app ($(du -sh dist/macWinBoat.app | cut -f1))"
