set -euo pipefail
mode="${1:-check}"
case "$mode" in
  check|ipa) ;;
  *) echo 'Usage: bash build.sh [check|ipa]' >&2; exit 2 ;;
esac
cd "$(dirname "$0")"
root="$PWD"
export SDKROOT="$(xcrun --sdk iphoneos --show-sdk-path)"
if [ ! -f vendor/lib/libavformat.a ]; then
  mkdir -p build
  cd build
  curl --fail --location --retry 3 https://ffmpeg.org/releases/ffmpeg-8.0.4.tar.bz2 -o ffmpeg.tar.bz2
  tar -xjf ffmpeg.tar.bz2
  cd ffmpeg-8.0.4
  ./configure --prefix="$root/vendor" --enable-cross-compile --target-os=darwin --arch=arm64 \
    --cc="$(xcrun --sdk iphoneos -f clang)" --sysroot="$SDKROOT" --disable-autodetect \
    --extra-cflags='-target arm64-apple-ios26.0' --extra-ldflags='-target arm64-apple-ios26.0' \
    --disable-programs --disable-doc --disable-debug --disable-everything --disable-avdevice \
    --disable-swscale --disable-swresample --disable-avfilter --enable-securetransport \
    --enable-protocol=file,https,tls,tcp,rtmp,rtmps,http --enable-demuxer=hls,mov,mpegts,flv,aac \
    --enable-parser=h264,hevc,aac --enable-decoder=h264,hevc,aac --enable-muxer=mp4 --enable-bsf=aac_adtstoasc
  make -j3 install
  cd "$root"
fi
unset SDKROOT
xcodegen generate
xcodebuild -project Recorder.xcodeproj -scheme Recorder -configuration Release -destination 'generic/platform=iOS' -derivedDataPath build/device CODE_SIGNING_ALLOWED=NO build
if [ "$mode" = check ]; then
  echo 'Device build passed; IPA packaging skipped.'
  exit 0
fi
mkdir -p build/ipa/Payload
ditto build/device/Build/Products/Release-iphoneos/Recorder.app build/ipa/Payload/Recorder.app
cd build/ipa
ditto -c -k --keepParent Payload ../Recorder.ipa
