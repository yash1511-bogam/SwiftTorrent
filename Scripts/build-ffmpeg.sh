#!/bin/bash
# Builds FFmpeg from its official source with just what Video & Audio needs, which makes it a quarter of
# the size of a general build. fetch-media-tools.sh runs this when its versions or options change. It
# takes a few minutes, and the result is kept in Vendor/FFmpeg.
#
# Every decoder, demuxer and network protocol FFmpeg has is included, so whatever a site sends can be
# read. Left out are the encoders, output formats and filters SwiftTorrent can't reach. TLS, XML,
# hardware video and AAC come from macOS itself.
set -euo pipefail

FFMPEG=9.1
SOURCES="
ffmpeg.tar.xz 1a4d394ae63d190a526cd052eb4415c156b5c5e2df37efab41a7de0b8fde2433 https://ffmpeg.org/releases/ffmpeg-$FFMPEG.tar.xz
dav1d.tar.xz 686616b7c69eb88d44459391ab25cac13b6647a3b288835c5784e71c1514a5c5 https://downloads.videolan.org/pub/videolan/dav1d/1.5.4/dav1d-1.5.4.tar.xz
ogg.tar.xz 5c8253428e181840cd20d41f3ca16557a9cc04bad4a3d04cce84808677fa1061 https://downloads.xiph.org/releases/ogg/libogg-1.3.6.tar.xz
vorbis.tar.xz b33cc4934322bcbf6efcbacf49e3ca01aadbea4114ec9589d1b1e9d20f72954b https://downloads.xiph.org/releases/vorbis/libvorbis-1.3.7.tar.xz
opus.tar.gz 6ffcb593207be92584df15b32466ed64bbec99109f007c82205f0194572411a1 https://downloads.xiph.org/releases/opus/opus-1.6.1.tar.gz
lame.tar.gz 3df5124d5ad3a98312ffd7ba6a9b36230e4f8a3e66d3ce0f425e336c32d216eb https://downloads.sourceforge.net/project/lame/lame/4.0/lame-4.0.tar.gz
vpx.tar.gz 1020f184046187baa2985dbde38e0691f49c44088bca7a1842b0236c6081dc0a https://github.com/webmproject/libvpx/archive/refs/tags/v1.17.0.tar.gz
"

root=$(cd "$(dirname "$0")/.." && pwd -P)
out="$root/Vendor/FFmpeg"
stamp=$(shasum -a 256 "$root/Scripts/build-ffmpeg.sh" | cut -c1-16)
[ "$(cat "$out/version" 2>/dev/null || true)" = "$stamp" ] && exit 0

# The codecs' build systems don't allow spaces in paths, so everything happens in a temporary folder.
work=$(mktemp -d /tmp/ffmpeg-build.XXXXXX)
finish() {
  status=$?
  if [ $status != 0 ]; then
    for log in "$work"/*.log; do if [ -s "$log" ]; then echo "── $(basename "$log")" && tail -15 "$log"; fi; done >&2
    echo "error: building FFmpeg failed" >&2
  fi
  rm -rf "$work"
  exit $status
}
trap finish EXIT
prefix="$work/libs"
jobs=$(sysctl -n hw.ncpu)
mkdir -p "$prefix/lib/pkgconfig"

echo "Building FFmpeg $FFMPEG. This happens once and takes a few minutes…"
echo "$SOURCES" | while read -r name sum url; do
  [ -n "$name" ] || continue
  curl --fail --silent --show-error --location --retry 3 --output "$work/$name" "$url"
  echo "$sum  $work/$name" | shasum -a 256 --check --quiet || { echo "error: $name doesn't match its checksum" >&2; exit 1; }
done
unpack() { mkdir -p "$work/$1" && tar xf "$work/$1".tar.* -C "$work/$1" --strip-components 1 && cd "$work/$1"; }

# dav1d needs Meson and Ninja, and FFmpeg needs pkg-config. They're only used here.
python3 -m venv "$work/tools"
"$work/tools/bin/pip" install --quiet --disable-pip-version-check "meson>=1.4,<2" ninja pkgconf
export PATH="$work/tools/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export PKG_CONFIG_PATH="$prefix/lib/pkgconfig" PKG_CONFIG_LIBDIR="$prefix/lib/pkgconfig"
export MACOSX_DEPLOYMENT_TARGET=26.0
flags="-O3 -arch arm64 -mmacosx-version-min=26.0 -ffunction-sections -fdata-sections"
static() { ./configure -q --prefix="$prefix" --disable-shared CFLAGS="$flags" "$@" && make -sj4 install; }

# The libraries don't depend on each other, except Vorbis on Ogg, so they build side by side.
dav1d() {
  unpack dav1d
  meson setup build --prefix="$prefix" --libdir=lib --buildtype=release --default-library=static \
    -Denable_tools=false -Denable_tests=false -Denable_examples=false
  ninja -j4 -C build install
}
vorbis() {
  unpack ogg
  static
  unpack vorbis
  sed -i '' 's/-force_cpusubtype_ALL//g' configure
  static --with-ogg="$prefix" --disable-docs --disable-examples --disable-oggtest
}
opus() { unpack opus; static --disable-doc --disable-extra-programs; }
lame() { unpack lame; static --disable-frontend --disable-decoder; }
vpx() {
  unpack vpx
  ./configure --prefix="$prefix" --disable-vp8 --disable-vp9-decoder --enable-vp9-highbitdepth \
    --disable-examples --disable-tools --disable-docs --disable-unit-tests
  make -sj4 install
}
builds=""
for library in dav1d vorbis opus lame vpx; do
  (set -e; $library) > "$work/$library.log" 2>&1 &
  builds="$builds $!"
done
for build in $builds; do wait "$build"; done

sdk=$(xcrun --show-sdk-path)
printf 'Name: libXML\nVersion: 2.9.13\nDescription: The copy in macOS\nLibs: -lxml2\nCflags: -I%s/usr/include/libxml2\n' "$sdk" \
  > "$prefix/lib/pkgconfig/libxml-2.0.pc"

unpack ffmpeg
./configure --cc=clang --arch=arm64 --pkg-config-flags=--static --optflags=-Os \
  --disable-shared --enable-static --disable-debug --disable-doc --disable-ffplay --disable-ffprobe --disable-autodetect \
  --extra-cflags="-I$prefix/include -mmacosx-version-min=26.0 -ffunction-sections -fdata-sections" \
  --extra-ldflags="-L$prefix/lib -mmacosx-version-min=26.0 -Wl,-dead_strip" --extra-libs=-liconv \
  --enable-version3 --enable-securetransport --enable-videotoolbox --enable-audiotoolbox \
  --enable-zlib --enable-bzlib --enable-iconv --enable-libxml2 \
  --enable-libdav1d --enable-libmp3lame --enable-libopus --enable-libvorbis --enable-libvpx \
  --disable-indevs --disable-outdevs --disable-encoders --disable-muxers --disable-filters \
  --enable-encoder=h264_videotoolbox,hevc_videotoolbox,mpeg4,libvpx_vp9,png,mjpeg \
  --enable-encoder=aac,aac_at,alac,flac,libmp3lame,libopus,libvorbis,'pcm_*',mov_text,srt,subrip,webvtt,ass \
  --enable-muxer=mp4,mov,ipod,m4v,tgp,tg2,matroska,matroska_audio,webm,avi,flv,mpegts,h264,hevc \
  --enable-muxer=mp3,adts,wav,flac,ogg,oga,ogv,opus,aiff,caf,ac3,eac3,'pcm_*',image2,mjpeg,null,ffmetadata,srt,webvtt,ass \
  --enable-filter=scale,format,aformat,aresample,null,anull,trim,atrim,fps,setpts,asetpts,settb,asettb,setsar,setdar \
  --enable-filter=crop,pad,transpose,hflip,vflip,rotate,volume,pan,concat,copy,acopy,tonemap,colorspace,yadif \
  --enable-filter=hwdownload,hwupload,select,aselect,overlay,split,asplit >> "$work/ffmpeg.log" 2>&1
# Optimizing for size costs nothing where the work is in assembly, as in most video. The parts below do
# theirs in C, mainly for audio, so they're optimized for speed.
cat >> ffbuild/config.mak <<'END'
$(addprefix libavcodec/,aacenc.o aacenc_is.o aacenc_tns.o aaccoder.o aacpsy.o psymodel.o alacenc.o alac.o alacdsp.o \
  lpc.o flacenc.o flacdsp.o flacdec.o mpeg4videoenc.o mpegvideo_enc.o mpegvideo_dec.o mpegvideo.o motion_est.o \
  ratecontrol.o jfdctint.o jfdctfst.o mdct15.o kbdwin.o sinewin.o vorbisdec.o vorbisdsp.o mpegaudiodec_float.o \
  mpegaudiodsp_float.o pcm.o audio_frame_queue.o): CFLAGS += -O3
libavcodec/aac/%.o libavcodec/opus/%.o libswresample/%.o: CFLAGS += -O3
libavutil/tx.o libavutil/tx_float.o libavutil/tx_double.o libavutil/tx_int32.o libavutil/float_dsp.o libavutil/crc.o: CFLAGS += -O3
END
make -sj"$jobs" ffmpeg >> "$work/ffmpeg.log" 2>&1
strip -rSTx ffmpeg
codesign --force --sign - ffmpeg 2>> "$work/ffmpeg.log"
./ffmpeg -hide_banner -version | head -1 >> "$work/ffmpeg.log"

rm -rf "$out"
mkdir -p "$out"
cp ffmpeg "$out/ffmpeg"
echo "$stamp" > "$out/version"
echo "FFmpeg is ready in Vendor/FFmpeg ($(du -h "$out/ffmpeg" | cut -f1 | tr -d ' '))."
