set -euo pipefail
mode="${1:-check}"
case "$mode" in
  validate|check|simulator|ipa) ;;
  *) echo 'Usage: bash build.sh [validate|check|simulator|ipa]' >&2; exit 2 ;;
esac
cd "$(dirname "$0")"
root="$PWD"
if [ "$mode" = validate ]; then
  for tool in swiftc xcrun xcodebuild xcodegen; do
    command -v "$tool" >/dev/null || { echo "Missing required tool: $tool" >&2; exit 1; }
  done
  mkdir -p build
  swiftc Sources/RecordingPolicy.swift Tests/main.swift -o build/check-policy
  ./build/check-policy
  bash build.sh check
  bash build.sh simulator
  exit 0
fi
sdk=iphoneos
target=arm64-apple-ios26.0
prefix="$root/vendor"
if [ "$mode" = simulator ]; then
  sdk=iphonesimulator
  target=arm64-apple-ios26.0-simulator
  prefix="$root/build/simulator-vendor"
fi
unset SDKROOT
if [ ! -f "$prefix/lib/libavformat.a" ]; then
  target_sdk=$(xcrun --sdk "$sdk" --show-sdk-path)
  host_sdk=$(xcrun --sdk macosx --show-sdk-path)
  host_cc=$(xcrun --sdk macosx -f clang)
  printf '#include <ctype.h>\n' | "$host_cc" -isysroot "$host_sdk" -std=c11 -x c -fsyntax-only -
  mkdir -p "build/$sdk"
  cd "build/$sdk"
  curl --fail --location --retry 3 https://ffmpeg.org/releases/ffmpeg-8.0.4.tar.bz2 -o ffmpeg.tar.bz2
  tar -xjf ffmpeg.tar.bz2
  cd ffmpeg-8.0.4
  ./configure --prefix="$prefix" --enable-cross-compile --target-os=darwin --arch=arm64 \
    --cc="$(xcrun --sdk "$sdk" -f clang)" --sysroot="$target_sdk" --disable-autodetect \
    --host-cc="$host_cc" --host-cflags="-isysroot $host_sdk" --host-ldflags="-isysroot $host_sdk" \
    --extra-cflags="-target $target" --extra-ldflags="-target $target" \
    --disable-programs --disable-doc --disable-debug --disable-everything --disable-avdevice \
    --disable-swscale --disable-swresample --disable-avfilter --enable-securetransport \
    --enable-protocol=file,https,tls,tcp,rtmp,rtmps,http --enable-demuxer=hls,mov,mpegts,flv,aac \
    --enable-parser=h264,hevc,aac --enable-decoder=h264,hevc,aac --enable-muxer=mp4 --enable-bsf=aac_adtstoasc || {
      tail -n 45 ffbuild/config.log >&2
      exit 1
    }
  make -j3 install
  cd "$root"
fi
if [ "$mode" = simulator ]; then
  xcodegen generate --spec simulator.yml
  xcodebuild -project Recorder.xcodeproj -scheme RecorderInteraction -configuration Debug \
    -destination 'generic/platform=iOS Simulator' -derivedDataPath build/simulator \
    ARCHS=arm64 HEADER_SEARCH_PATHS="$prefix/include" LIBRARY_SEARCH_PATHS="$prefix/lib" build
  device_spec=$(xcrun simctl list devices available -j | python3 -c '
import json, sys
choices = []
for runtime, devices in json.load(sys.stdin)["devices"].items():
    if ".iOS-" not in runtime: continue
    version = tuple(map(int, runtime.split(".iOS-")[-1].split("-")))
    if version < (26,): continue
    for device in devices:
        if device["name"].startswith("iPhone") and device.get("deviceTypeIdentifier"):
            choices.append(("Air" in device["name"], version, device["deviceTypeIdentifier"], runtime))
if not choices: sys.exit("No available iPhone runtime for iOS 26+")
print(*max(choices)[2:])')
  read -r model runtime <<< "$device_spec"
  echo "Simulator: $model $runtime"
  timed_simctl() {
    python3 - "$@" <<'PY'
import subprocess, sys
limit, action, *args = sys.argv[1:]
try:
    result = subprocess.run(['xcrun', 'simctl', action, *args], timeout=int(limit))
except subprocess.TimeoutExpired:
    print(f'simctl {action} timed out after {limit}s', file=sys.stderr)
    sys.exit(124)
sys.exit(result.returncode)
PY
  }
  cleanup_device() {
    if [ -n "${device:-}" ]; then
      timed_simctl 20 shutdown "$device" || true
      timed_simctl 20 delete "$device" || true
      device=''
    fi
  }
  device=''
  trap cleanup_device EXIT
  for attempt in 1 2; do
    echo "Simulator boot attempt $attempt/2 (360s boot timeout)"
    if device=$(timed_simctl 60 create "Recorder validation $attempt" "$model" "$runtime") &&
       [ -n "$device" ] && timed_simctl 360 bootstatus "$device" -b; then
      break
    fi
    echo "Simulator boot attempt $attempt failed" >&2
    cleanup_device
    if [ "$attempt" = 2 ]; then exit 1; fi
  done
  xcrun simctl install "$device" build/simulator/Build/Products/Debug-iphonesimulator/Recorder.app
  for appearance in light dark; do
    xcrun simctl ui "$device" appearance "$appearance"
    launch=$(xcrun simctl launch --terminate-running-process "$device" app.personal.localrecorder)
    pid=${launch##*: }
    [[ "$pid" =~ ^[0-9]+$ ]]
    sleep 8
    kill -0 "$pid"
    xcrun simctl io "$device" screenshot "build/home-$appearance.png"
    test -s "build/home-$appearance.png"
  done
  xcrun simctl terminate "$device" app.personal.localrecorder
  xcodebuild -project Recorder.xcodeproj -scheme RecorderInteraction -configuration Debug \
    -destination "platform=iOS Simulator,id=$device" -derivedDataPath build/simulator \
    -parallel-testing-enabled NO ARCHS=arm64 HEADER_SEARCH_PATHS="$prefix/include" LIBRARY_SEARCH_PATHS="$prefix/lib" test
  echo 'Simulator launch and interaction checks passed; IPA packaging skipped.'
  exit 0
fi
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
