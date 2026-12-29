#!/usr/bin/env bash
set -euo pipefail

SRCLIB_ROOT="${SRCLIB_ROOT:-/home/vagrant/build/srclib}"
mkdir -p "$SRCLIB_ROOT"

clone_tag() {
  local dir="$1"
  local url="$2"
  local tag="$3"
  if [ ! -d "$SRCLIB_ROOT/$dir" ]; then
    echo "[fetch] $dir @ $tag"
    git clone --depth 1 --branch "$tag" "$url" "$SRCLIB_ROOT/$dir"
  fi
}

clone_commit() {
  local dir="$1"
  local url="$2"
  local sha="$3"
  if [ ! -d "$SRCLIB_ROOT/$dir" ]; then
    echo "[fetch] $dir @ $sha"
    git init "$SRCLIB_ROOT/$dir"
    git -C "$SRCLIB_ROOT/$dir" remote add origin "$url"
    git -C "$SRCLIB_ROOT/$dir" fetch --depth 1 origin "$sha"
    git -C "$SRCLIB_ROOT/$dir" checkout FETCH_HEAD
  fi
}

clone_tag "media-kit-libmpv-android-video-build" "https://github.com/media-kit/libmpv-android-video-build.git" "v1.1.7"
clone_commit "media-kit-android-helper" "https://github.com/media-kit/media-kit-android-helper.git" "42054e5d479f39ccbb0ae604862e2bcaf59b74c2"
clone_commit "mpv" "https://github.com/mpv-player/mpv.git" "78d43740f52db817d98bcf24fb30a76ab6fa13ff"
clone_tag "FFmpeg" "https://github.com/FFmpeg/FFmpeg.git" "n6.0"

if [ ! -d "$SRCLIB_ROOT/mbedtls" ]; then
  clone_tag "mbedtls" "https://github.com/Mbed-TLS/mbedtls.git" "v3.4.0"
  git -C "$SRCLIB_ROOT/mbedtls" submodule update --init
fi

clone_tag "dav1d" "https://code.videolan.org/videolan/dav1d.git" "1.2.0"

if [ ! -d "$SRCLIB_ROOT/libxml2" ]; then
  clone_tag "libxml2" "https://gitlab.gnome.org/GNOME/libxml2.git" "v2.10.3"
  rm -rf "$SRCLIB_ROOT/libxml2/fuzz"
fi

clone_tag "freetype" "https://gitlab.freedesktop.org/freetype/freetype.git" "VER-2-13-0"
clone_tag "fribidi" "https://github.com/fribidi/fribidi.git" "v1.0.12"
clone_tag "harfbuzz" "https://github.com/harfbuzz/harfbuzz.git" "7.2.0"
clone_tag "libass" "https://github.com/libass/libass.git" "0.17.1"

echo "[fetch] All libmpv sources ready in $SRCLIB_ROOT"
