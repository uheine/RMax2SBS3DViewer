#!/bin/bash
# Baut FFmpeg aus den Quellen als statische Bibliotheken für iPhone und Simulator (arm64).
# Nur LGPL-Teile, nur Demuxer und Decoder, die der Abspieler braucht.
# Ergebnis: Vendor/FFmpeg/iphoneos und Vendor/FFmpeg/iphonesimulator (je include/ und lib/).
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="${FFMPEG_VERSION:-9.1}"
OUT="$PWD/Vendor/FFmpeg"
WORK="$PWD/build/ffmpeg"
MIN_IOS=17.0
mkdir -p "$WORK"

TAR="$WORK/ffmpeg-$VERSION.tar.xz"
[ -f "$TAR" ] || curl -fL "https://ffmpeg.org/releases/ffmpeg-$VERSION.tar.xz" -o "$TAR"

DEMUXERS=matroska,avi,mov,mpegts,mpegps,flv,asf,ogg,m4v,h264,hevc
DECODERS=h264,hevc,mpeg4,msmpeg4v1,msmpeg4v2,msmpeg4v3,mpeg1video,mpeg2video,vc1,wmv1,wmv2,wmv3,vp8,vp9,mjpeg,theora
DECODERS+=,aac,aac_latm,ac3,eac3,mp2,mp3,dca,flac,opus,vorbis,truehd,alac,wmav1,wmav2,wmapro
DECODERS+=,pcm_s16le,pcm_s16be,pcm_s24le,pcm_s32le,pcm_f32le,pcm_u8
PARSERS=h264,hevc,mpeg4video,mpegvideo,vc1,vp8,vp9,mjpeg,aac,aac_latm,ac3,mpegaudio,dca,flac,opus,vorbis

build() {
    local sdk=$1 minflag=$2
    local sysroot src
    sysroot=$(xcrun --sdk "$sdk" --show-sdk-path)
    src="$WORK/src-$sdk"
    rm -rf "$src" && mkdir -p "$src"
    tar -xf "$TAR" -C "$src" --strip-components 1
    local cflags="-arch arm64 -isysroot $sysroot $minflag=$MIN_IOS -O2"
    (
        cd "$src"
        ./configure \
            --prefix="$OUT/$sdk" \
            --enable-cross-compile --target-os=darwin --arch=arm64 \
            --cc="$(xcrun -f clang)" --sysroot="$sysroot" \
            --extra-cflags="$cflags" --extra-ldflags="$cflags" \
            --disable-programs --disable-doc --disable-debug --disable-network --disable-autodetect \
            --enable-static --disable-shared --enable-pic \
            --disable-everything --enable-zlib \
            --enable-avformat --enable-avcodec --enable-swscale --enable-swresample \
            --enable-protocol=file \
            --enable-demuxer="$DEMUXERS" --enable-decoder="$DECODERS" --enable-parser="$PARSERS"
        make -j"$(sysctl -n hw.ncpu)"
        make install
    )
}

rm -rf "$OUT"
build iphoneos -mios-version-min
build iphonesimulator -mios-simulator-version-min
echo "FFmpeg $VERSION fertig: $OUT"
