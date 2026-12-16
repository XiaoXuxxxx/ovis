#!/usr/bin/env bash
# Fetches what OvisSpeech links and bundles: sherpa-onnx with onnxruntime (prebuilt xcframeworks) into vendor/, and
# the models in models.json into Sources/OvisSpeech/Resources/model/<id>/. Every download is pinned by sha256; a file
# already there with the right hash is not fetched again. OVIS_SPEECH_MODELS=0 skips the models (about 1 GB): the app
# then dictates with Apple's recognizer only.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
CACHE=${OVIS_IOS_DEPS:-${XDG_CACHE_HOME:-$HOME/.cache}/ovis-ios}
RES=$HERE/Sources/OvisSpeech/Resources
mkdir -p "$CACHE/dl"

check() { echo "$1  $2" | shasum -a 256 -c --status 2>/dev/null; }
fetch() {  # url sha256 destination
  if [ -f "$3" ] && check "$2" "$3"; then return; fi
  curl -fL --retry 3 -o "$3.part" "$1"
  if ! check "$2" "$3.part"; then echo "sha256 mismatch: $1" >&2; rm -f "$3.part"; exit 1; fi
  mv "$3.part" "$3"
}

if [ ! -d "$HERE/vendor/onnxruntime.xcframework" ]; then
  fetch https://huggingface.co/csukuangfj2/sherpa-onnx-libs/resolve/36a80f6039f7bf0a45d0be9a420e90ff998b01e5/sherpa-onnx-v1.13.4-ios.tar.bz2 \
    e03602895eee89aaac143848fa545f40f21376599e9116078e308c3b9b783199 "$CACHE/dl/sherpa-onnx-v1.13.4-ios.tar.bz2"
  rm -rf "$HERE/vendor.tmp" && mkdir -p "$HERE/vendor.tmp"
  tar -xjf "$CACHE/dl/sherpa-onnx-v1.13.4-ios.tar.bz2" -C "$HERE/vendor.tmp"
  rm -rf "$HERE/vendor" && mkdir -p "$HERE/vendor"
  mv "$HERE/vendor.tmp/build-ios/sherpa-onnx.xcframework" "$HERE/vendor/"
  mv "$HERE/vendor.tmp/build-ios/ios-onnxruntime/1.27.0/onnxruntime.xcframework" "$HERE/vendor/"
  rm -rf "$HERE/vendor.tmp"
fi

if [ "${OVIS_SPEECH_MODELS:-1}" != 0 ]; then
  /usr/bin/python3 -I -c '
import json, sys
for m in json.load(open(sys.argv[1])):
    for f, s in (m.get("sha256") or {}).items():
        print(m["id"], m["hf"], m["revision"], f, s, sep="\t")' "$RES/models.json" |
    while IFS=$'\t' read -r id repo rev file sum; do
      mkdir -p "$RES/model/$id"
      fetch "https://huggingface.co/$repo/resolve/$rev/$file" "$sum" "$RES/model/$id/$file"
    done
fi
echo "OvisSpeech ready in $HERE"
