#!/bin/sh
# Builds FreeRDP from source into a bottle folder (see fetch-bottles.py),
# replacing the bottle's FreeRDP: macWinBoat needs /app:command-pipe
# (FreeRDP 3.33+), and Homebrew's builds for macOS 14 and Intel stop at 3.31.
# Usage: build-freerdp.sh intel|arm PREFIX
set -eu
kind=$1; prefix=$(cd "$2" && pwd)
version=3.34.2
sha=257b0a89562166adc3e752a2425a4e26dead741f2eaed8afefb741c8f631d187
arch=$([ "$kind" = intel ] && echo x86_64 || echo arm64)
src=.build/freerdp-src; mkdir -p "$src"
tarball=$src/FreeRDP-$version.tar.gz
[ -f "$tarball" ] || curl -sSfL -o "$tarball" "https://github.com/FreeRDP/FreeRDP/archive/refs/tags/$version.tar.gz"
echo "$sha  $tarball" | shasum -a 256 -c --quiet
rm -rf "$src/$kind" && mkdir -p "$src/$kind" && tar -xzf "$tarball" -C "$src/$kind" --strip-components 1
# No hotkeys: they default to Right Shift plus a letter (D disconnects, M
# minimizes), which fires while typing. macWinBoat's settings file turns them
# off too, but a connection must never depend on finding it.
sed -i '' 's/{ "KMOD_RSHIFT" }/{ "KMOD_NONE" }/g' "$src/$kind/client/SDL/SDL3/sdl_input.cpp"
grep -q '{ "KMOD_RSHIFT" }' "$src/$kind/client/SDL/SDL3/sdl_input.cpp" && { echo "hotkey default not found"; exit 1; }
# The bottles' CMake and pkg-config files still name Homebrew's placeholders.
grep -rl --null --include='*.cmake' --include='*.pc' '@@HOMEBREW_' "$prefix/Cellar" 2>/dev/null |
  xargs -0 sed -i '' -e "s|@@HOMEBREW_PREFIX@@|$prefix|g" -e "s|@@HOMEBREW_CELLAR@@|$prefix/Cellar|g" 2>/dev/null || true
cellar=$prefix/Cellar/freerdp/$version
rm -rf "$cellar"
opt=$prefix/opt
cmake -S "$src/$kind" -B "$src/$kind/build" -G Ninja -Wno-dev \
  -DCMAKE_SYSTEM_NAME=Darwin -DCMAKE_SYSTEM_PROCESSOR=$arch \
  -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES=$arch -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 \
  -DCMAKE_INSTALL_PREFIX="$cellar" -DCMAKE_INSTALL_NAME_DIR="@@HOMEBREW_CELLAR@@/freerdp/$version/lib" \
  -DCMAKE_PREFIX_PATH="$opt/sdl3;$opt/sdl3_ttf;$opt/openssl@3;$opt/jansson;$opt/uriparser;$opt/jpeg-turbo;$opt/zstd" \
  -DCMAKE_FIND_FRAMEWORK=LAST -DCMAKE_IGNORE_PREFIX_PATH="/opt/homebrew;/usr/local" \
  -DOPENSSL_ROOT_DIR="$opt/openssl@3" -DCMAKE_CXX_FLAGS="-I$opt/sdl3_ttf/include" -DCMAKE_C_FLAGS="-I$opt/sdl3_ttf/include" \
  -DWITH_X11=OFF -DWITH_SERVER=OFF -DWITH_SHADOW=OFF -DWITH_PROXY=OFF -DWITH_SAMPLE=OFF \
  -DWITH_MANPAGES=OFF -DBUILD_TESTING=OFF -DWITH_CLIENT_MAC=OFF -DWITH_CLIENT_SDL=ON \
  -DWITH_CLIENT_SDL2=OFF -DWITH_CLIENT_SDL3=ON -DWITH_SDL_IMAGE_DIALOGS=OFF -DWITH_WEBVIEW=OFF \
  -DWITH_FFMPEG=OFF -DWITH_SWSCALE=OFF -DWITH_DSP_FFMPEG=OFF -DWITH_VIDEO_FFMPEG=OFF \
  -DWITH_INTERNAL_MD4=ON -DWITH_INTERNAL_MD5=ON -DWITH_INTERNAL_RC4=ON -DWITH_KRB5=OFF -DWITH_FIDO2=OFF -DCHANNEL_URBDRC=OFF -DWITH_CUPS=OFF -DWITH_FUSE=OFF \
  -DWITH_PKCS11=OFF -DWITH_OPUS=OFF -DWITH_PULSE=OFF -DWITH_ALSA=OFF -DWITH_OSS=OFF
cmake --build "$src/$kind/build"
cmake --install "$src/$kind/build" > /dev/null
cp "$src/$kind/LICENSE" "$cellar/LICENSE"
rm -f "$opt/freerdp"; ln -s "$cellar" "$opt/freerdp"
python3 -I - "$prefix/packages.json" "$version" <<'PY'
import json, sys
path, version = sys.argv[1:]
packages = json.load(open(path))
packages['freerdp'] = {'version': version, 'license': 'Apache-2.0',
                       'source': f'https://github.com/FreeRDP/FreeRDP/archive/refs/tags/{version}.tar.gz'}
json.dump(packages, open(path, 'w'), indent=1, sort_keys=True)
PY
echo "$kind: FreeRDP $version in $cellar"
