#!/usr/bin/env bash
set -euo pipefail

APP_ROOT="${APP_ROOT:-$(pwd)}"
SRCLIB_ROOT="${SRCLIB_ROOT:-/home/vagrant/build/srclib}"
ANDROID_HOME="${ANDROID_HOME:-/opt/android-sdk}"
NDK_VERSION="${NDK_VERSION:-25.2.9519653}"
PUB_CACHE="${PUB_CACHE:-$APP_ROOT/.pub-cache}"

export TZ=UTC
export LC_ALL=C.UTF-8
if [ -z "${SOURCE_DATE_EPOCH:-}" ]; then
  SOURCE_DATE_EPOCH="$(git -C "$APP_ROOT" log -n 1 --pretty=%ct 2>/dev/null || echo 1700000000)"
fi
export SOURCE_DATE_EPOCH
export NOCONFIGURE=1

TOOLCHAIN="$ANDROID_HOME/ndk/$NDK_VERSION/toolchains/llvm/prebuilt/linux-x86_64"
if [ ! -d "$TOOLCHAIN" ]; then
  echo "ERROR: Android NDK toolchain not found at $TOOLCHAIN" >&2
  exit 1
fi

if [ ! -d "$SRCLIB_ROOT" ]; then
  echo "ERROR: SRCLIB_ROOT directory not found at $SRCLIB_ROOT" >&2
  exit 1
fi
SRCLIB_ROOT="$(cd "$SRCLIB_ROOT" && pwd)"

for req in \
  media-kit-libmpv-android-video-build \
  media-kit-android-helper \
  mpv \
  FFmpeg \
  mbedtls \
  dav1d \
  libxml2 \
  freetype \
  fribidi \
  harfbuzz \
  libass; do
  if [ ! -d "$SRCLIB_ROOT/$req" ]; then
    echo "ERROR: Missing source library directory: $SRCLIB_ROOT/$req" >&2
    exit 1
  fi
done

WORK="/tmp/argus-libmpv-build"
export GIT_CEILING_DIRECTORIES="/tmp"
rm -rf "$WORK"
trap 'rm -rf "$WORK"' EXIT

cp -a "$SRCLIB_ROOT/media-kit-libmpv-android-video-build/buildscripts" "$WORK"
mkdir -p "$WORK/sdk"
ln -sfn "$ANDROID_HOME" "$WORK/sdk/android-sdk-linux"

mkdir -p "$WORK/deps"
cp -a "$SRCLIB_ROOT/mbedtls"  "$WORK/deps/mbedtls"
cp -a "$SRCLIB_ROOT/dav1d"    "$WORK/deps/dav1d"
cp -a "$SRCLIB_ROOT/libxml2"  "$WORK/deps/libxml2"
cp -a "$SRCLIB_ROOT/FFmpeg"   "$WORK/deps/ffmpeg"
cp -a "$SRCLIB_ROOT/freetype" "$WORK/deps/freetype"
cp -a "$SRCLIB_ROOT/fribidi"  "$WORK/deps/fribidi"
cp -a "$SRCLIB_ROOT/harfbuzz" "$WORK/deps/harfbuzz"
cp -a "$SRCLIB_ROOT/libass"   "$WORK/deps/libass"
cp -a "$SRCLIB_ROOT/mpv"      "$WORK/deps/mpv"

# Strip .git metadata so version scripts fall back to static VERSION/RELEASE files
# deterministically across shallow (CI) and full (F-Droid srclibs) clones.
rm -rf "$WORK/deps/"*/.git

# F-Droid's libxml2 srclib removes fuzz/; strip it from autotools configs so autoreconf succeeds.
if [ ! -d "$WORK/deps/libxml2/fuzz" ]; then
  sed -i 's| fuzz/Makefile||g' "$WORK/deps/libxml2/configure.ac"
  sed -i 's| fuzz||g' "$WORK/deps/libxml2/Makefile.am"
fi

# Apply official media-kit v1.1.7 patches
for dep_path in "$WORK/patches/"*; do
  if [ -d "$dep_path" ]; then
    dep="$(basename "$dep_path")"
    if [ -d "$WORK/deps/$dep" ]; then
      for p in "$dep_path"/*; do
        [ -f "$p" ] || continue
        echo "[patch] $dep <- $(basename "$p")"
        (cd "$WORK/deps/$dep" && patch -p1 < "$p")
      done
    fi
  fi
done

cp "$WORK/flavors/default.sh" "$WORK/scripts/ffmpeg.sh"
chmod +x "$WORK/build.sh" "$WORK/scripts/"*.sh
sed -i 's/sudo //g' "$WORK/build.sh"
sed -i "s/^v_ndk=.*/v_ndk=${NDK_VERSION}/" "$WORK/include/depinfo.sh"
sed -i 's|-Wl,-z,max-page-size=16384|-Wl,-z,max-page-size=16384 -Wl,--build-id=none|g' "$WORK/build.sh"
sed -i "/^wrap_mode = 'nodownload'/a c_link_args = ['-Wl,-O1,--icf=safe', '-Wl,-z,max-page-size=16384', '-Wl,--build-id=none']" "$WORK/build.sh"
sed -i 's|-Dmanpage-build=disabled|-Dmanpage-build=disabled -Dbuild-date=false|' "$WORK/scripts/mpv.sh"
if ! grep -q -- '-Dbuild-date=false' "$WORK/scripts/mpv.sh"; then
  echo "ERROR: Failed to disable mpv build-date timestamps" >&2
  exit 1
fi

echo "[build] Compiling libmpv.so (arm64-v8a) from source..."
(cd "$WORK" && ./build.sh --arch arm64 mpv)

STAGE="$WORK/stage/lib/arm64-v8a"
mkdir -p "$STAGE"

cp "$WORK/prefix/arm64-v8a/usr/local/lib/libmpv.so" "$STAGE/libmpv.so"
"$TOOLCHAIN/bin/llvm-strip" --strip-all "$STAGE/libmpv.so"

echo "[build] Compiling libmediakitandroidhelper.so (arm64-v8a) from source..."
"$TOOLCHAIN/bin/aarch64-linux-android21-clang++" \
  -std=c++17 -O2 -fPIC -shared \
  -static-libstdc++ \
  -Wl,-O1,--icf=safe -Wl,-z,max-page-size=16384 -Wl,--build-id=none \
  "$SRCLIB_ROOT/media-kit-android-helper/app/src/main/cpp/native-lib.cpp" \
  -llog -landroid \
  -o "$STAGE/libmediakitandroidhelper.so"
"$TOOLCHAIN/bin/llvm-strip" --strip-all "$STAGE/libmediakitandroidhelper.so"

OUT_DIR="$APP_ROOT/build/media_kit_libs_android_video/output"
rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR"

touch -d "@${SOURCE_DATE_EPOCH}" "$STAGE/libmediakitandroidhelper.so" "$STAGE/libmpv.so"
(cd "$WORK/stage" && zip -X -q "$OUT_DIR/default-arm64-v8a.jar" \
  lib/arm64-v8a/libmediakitandroidhelper.so \
  lib/arm64-v8a/libmpv.so)

mk_gradle="$(echo "$PUB_CACHE"/hosted/pub.dev/media_kit_libs_android_video-*/android/build.gradle)"
if [ ! -f "$mk_gradle" ]; then
  echo "ERROR: Could not locate media_kit_libs_android_video build.gradle in $PUB_CACHE" >&2
  exit 1
fi
sed -i '/^task downloadDependencies/,$d' "$mk_gradle"
if grep -q 'downloadDependencies' "$mk_gradle"; then
  echo "ERROR: Failed to strip downloadDependencies from $mk_gradle" >&2
  exit 1
fi

echo "[done] Native artifacts SHA-256:"
sha256sum "$STAGE/libmpv.so" "$STAGE/libmediakitandroidhelper.so" "$OUT_DIR/default-arm64-v8a.jar"
