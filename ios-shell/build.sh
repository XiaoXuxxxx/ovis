#!/usr/bin/env bash
# Cross-builds out/Ovis.ipa (unsigned, ad-hoc signed with ldid) on Linux, from what deps.sh prepared.
# Run inside: nix shell nixpkgs#llvmPackages_21.clang-unwrapped nixpkgs#llvmPackages_21.lld nixpkgs#llvm nixpkgs#ldid nixpkgs#zip nixpkgs#jq
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
DEPS=${OVIS_IOS_DEPS:-${XDG_CACHE_HOME:-$HOME/.cache}/ovis-ios}
SDK=$DEPS/sdk/iPhoneOS16.5.sdk
SHERPA=$DEPS/sherpa/build-ios/sherpa-onnx.xcframework/ios-arm64
ORT=$DEPS/sherpa/ort-arm64.a
SSH=$DEPS/ssh
OUT=$HERE/out
APP=$OUT/Payload/Ovis.app

rm -rf "$OUT"
mkdir -p "$APP/model"

clang -target arm64-apple-ios16.0 -isysroot "$SDK" -fobjc-arc -O2 -Wall -I "$SHERPA/Headers" \
  -c "$HERE/main.m" -o "$OUT/main.o"
clang -target arm64-apple-ios16.0 -isysroot "$SDK" -O2 -Wall -Wextra -Wno-unused-parameter -I "$SSH/include" \
  -c "$HERE/tunnel.c" -o "$OUT/tunnel.o"

ld64.lld -arch arm64 -platform_version ios 16.0 16.5 -syslibroot "$SDK" -dead_strip \
  -o "$APP/Ovis" "$OUT/main.o" "$OUT/tunnel.o" "$SSH/lib/libssh2.a" "$SSH/lib/libcrypto.a" \
  "$SHERPA/libsherpa-onnx.a" "$ORT" \
  -framework UIKit -framework Foundation -framework CoreFoundation -framework AVFoundation \
  -framework CoreML -framework CoreGraphics -framework WebKit -framework Security -lc++ -lobjc -lSystem

ldid -S "$APP/Ovis"
# each models.json entry with an "hf" repo ships its files in model/<id>/; the bundled copy keeps only what the app reads
jq -r '.[] | select(.hf) | [.id, (.files[])] | @tsv' "$HERE/models.json" | while IFS=$'\t' read -r id files; do
  mkdir -p "$APP/model/$id"
  for f in $files; do cp "$DEPS/models/$id/$f" "$APP/model/$id/"; done
done
jq 'map(del(.hf, .revision, .sha256))' "$HERE/models.json" > "$APP/models.json"
cp "$HERE/Info.plist" "$HERE/typhoon-speech.js" "$APP/"
cp "$HERE/../apps/web/public/apple-touch-icon.png" "$APP/AppIcon60x60@3x.png"
cp "$HERE/../apps/web/public/apple-touch-icon.png" "$APP/AppIcon60x60@2x.png"
(cd "$OUT" && zip -qr Ovis.ipa Payload)
ls -lh "$OUT/Ovis.ipa"
