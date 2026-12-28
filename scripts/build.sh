#!/bin/bash
# LCVideoRotateHook 独立编译脚本：在 macOS + Xcode 上运行，产物 dist/LCVideoRotateHook.dylib
set -euo pipefail
cd "$(dirname "$0")/.."
SDK_PATH="$(xcrun --sdk iphoneos --show-sdk-path)"
mkdir -p build dist
xcrun --sdk iphoneos clang -target arm64-apple-ios16.0 -isysroot "$SDK_PATH" \
  -dynamiclib -fobjc-arc -fblocks -Oz -g0 -Wall -Wextra \
  -Wno-unused-parameter -Wno-deprecated-declarations \
  -framework Foundation -framework UIKit \
  -Wl,-needed_framework,Security \
  -install_name "@rpath/LCVideoRotateHook.dylib" \
  -Wl,-undefined,dynamic_lookup -Wl,-no_fixup_chains -Wl,-dead_strip \
  Sources/LCVideoRotateHook.m \
  -o "build/LCVideoRotateHook.dylib"
strip -S -x build/LCVideoRotateHook.dylib || true
codesign --force --sign - --timestamp=none \
  --identifier com.cadenrafael.lcvideorotatehook \
  build/LCVideoRotateHook.dylib
codesign --verify --strict --verbose=2 build/LCVideoRotateHook.dylib
python3 scripts/verify_macho.py build/LCVideoRotateHook.dylib
cp build/LCVideoRotateHook.dylib dist/LCVideoRotateHook.dylib
echo "BUILD VERIFIED -> dist/LCVideoRotateHook.dylib"
ls -l dist/
