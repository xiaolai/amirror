#!/bin/bash
# Rebuild the full-device client from the pinned corresponding sources.
set -euo pipefail
patch_dir="$(cd "$(dirname "$0")" && pwd)"
cache=$1
work=$2
output=$3
for tool in cmake meson ninja pkg-config; do
    command -v "$tool" >/dev/null || { echo "Building the hosted scrcpy client requires $tool." >&2; exit 1; }
done
mkdir -p "$work"
cd "$work"
for archive in scrcpy-5.0.1.tar.gz SDL-3.4.18.tar.gz dav1d-1.5.4.tar.xz ffmpeg-9.0.2.tar.xz; do
    tar xf "$cache/$archive"
done
source="$PWD/scrcpy-5.0.1"
patch -d "$source" -p1 < "$patch_dir/hosted-scrcpy.patch"
cp "$patch_dir"/hosted_viewer.{h,c} "$source/app/src/"

sdk=$(xcrun --sdk macosx --show-sdk-path)
clang=$(xcrun --find clang)
jobs=$(sysctl -n hw.logicalcpu)
export MACOSX_DEPLOYMENT_TARGET=14.0
export SDKROOT="$sdk"

for arch in arm64 x86_64; do
    prefix="$PWD/deps-$arch"
    clang_args=("-arch" "$arch" "-isysroot" "$sdk" "-mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET")
    # Meson cross files prevent configuration tests from trying to run Intel
    # executables on Apple Silicon (or the reverse).
    cat > "$arch.ini" <<CROSS
[binaries]
c = '$clang'
objc = '$clang'
ar = '/usr/bin/ar'
strip = '/usr/bin/strip'
pkg-config = 'pkg-config'
[host_machine]
system = 'darwin'
cpu_family = '$(if [[ "$arch" == arm64 ]]; then echo aarch64; else echo x86_64; fi)'
cpu = '$arch'
endian = 'little'
[built-in options]
c_args = ['-arch', '$arch', '-isysroot', '$sdk']
c_link_args = ['-arch', '$arch', '-isysroot', '$sdk']
[properties]
needs_exe_wrapper = true
CROSS
    export PKG_CONFIG_LIBDIR="$prefix/lib/pkgconfig"
    unset PKG_CONFIG_PATH
    cmake -S SDL-release-3.4.18 -B "sdl-$arch" -G Ninja \
        -DCMAKE_INSTALL_PREFIX="$prefix" -DCMAKE_OSX_ARCHITECTURES="$arch" \
        -DCMAKE_BUILD_TYPE=Release -DSDL_SHARED=OFF -DSDL_STATIC=ON -DSDL_TEST_LIBRARY=OFF
    cmake --build "sdl-$arch" -j "$jobs"
    cmake --install "sdl-$arch"

    asm=()
    ffmpeg_asm=()
    if [[ "$arch" == x86_64 ]] && ! command -v nasm >/dev/null; then
        asm=(-Denable_asm=false)
        ffmpeg_asm=(--disable-x86asm)
    fi
    meson setup "dav1d-$arch" dav1d-1.5.4 --cross-file "$arch.ini" --prefix "$prefix" \
        --libdir=lib --buildtype=release --default-library=static -Denable_tools=false -Denable_tests=false \
        ${asm[@]+"${asm[@]}"}
    meson compile -C "dav1d-$arch" -j "$jobs"
    meson install -C "dav1d-$arch"

    mkdir "ffmpeg-$arch"
    (
        cd "ffmpeg-$arch"
        ../ffmpeg-9.0.2/configure --prefix="$prefix" --cc="$clang" --arch="$arch" --target-os=darwin \
            --enable-cross-compile --pkg-config-flags=--static \
            --extra-cflags="${clang_args[*]}" --extra-ldflags="${clang_args[*]}" \
            --enable-static --disable-shared --disable-autodetect --disable-programs --disable-doc \
            --disable-avdevice --disable-swscale --disable-avfilter --disable-network --disable-everything \
            --enable-swresample --enable-libdav1d --enable-zlib --enable-videotoolbox \
            --enable-decoder=h264,hevc,av1,vp8,vp9,libdav1d,pcm_s16le,opus,aac,flac,png \
            --enable-hwaccel=h264_videotoolbox,hevc_videotoolbox,av1_videotoolbox,vp9_videotoolbox \
            --enable-protocol=file --enable-demuxer=image2 --enable-parser=png \
            --enable-muxer=matroska,mp4,opus,flac,wav ${ffmpeg_asm[@]+"${ffmpeg_asm[@]}"}
        make -j "$jobs"
        make install
    )

    # Full-device ADB uses the SDK and UHID backends. The separate upstream
    # executable remains bundled for the app launcher and USB/OTG tooling.
    meson setup "scrcpy-$arch" "$source" --cross-file "$arch.ini" --buildtype=release \
        -Dcompile_server=false -Dportable=true -Dstatic=true -Dusb=false
    meson compile -C "scrcpy-$arch" -j "$jobs"
done

xcrun lipo -create scrcpy-arm64/app/scrcpy scrcpy-x86_64/app/scrcpy -output "$output"
