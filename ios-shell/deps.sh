#!/usr/bin/env bash
# Fetches and prepares what build.sh links and bundles, in $OVIS_IOS_DEPS (default ~/.cache/ovis-ios): the iOS SDK,
# sherpa-onnx with onnxruntime, libcrypto + libssh2 cross-built for iOS, and the models listed in models.json.
# Every download is pinned by sha256; a file already there with the right hash is not fetched again.
# Run inside: nix shell nixpkgs#llvmPackages_21.clang-unwrapped nixpkgs#llvm nixpkgs#perl nixpkgs#gnumake nixpkgs#jq nixpkgs#curl
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
DEPS=${OVIS_IOS_DEPS:-${XDG_CACHE_HOME:-$HOME/.cache}/ovis-ios}
mkdir -p "$DEPS/dl"

fetch() {  # url sha256 destination
  if [ -f "$3" ] && echo "$2  $3" | sha256sum -c --status; then return; fi
  curl -fL --retry 3 -o "$3.part" "$1"
  if ! echo "$2  $3.part" | sha256sum -c --status; then echo "sha256 mismatch: $1" >&2; rm -f "$3.part"; exit 1; fi
  mv "$3.part" "$3"
}

# The iOS 16.5 SDK theos publishes. onnxruntime references CoreML classes newer than it, weakly: listing them in the
# stub makes them bind as weak imports instead of failing the link.
SDK=$DEPS/sdk/iPhoneOS16.5.sdk
if [ ! -d "$SDK" ]; then
  fetch https://github.com/theos/sdks/releases/download/master-146e41f/iPhoneOS16.5.sdk.tar.xz \
    5e0fd3f01266cce4ce012d4a99b38eb56578fca40d09edc81cd83dee958202fb "$DEPS/dl/iPhoneOS16.5.sdk.tar.xz"
  rm -rf "$DEPS/sdk.tmp" && mkdir -p "$DEPS/sdk.tmp"
  tar -xf "$DEPS/dl/iPhoneOS16.5.sdk.tar.xz" -C "$DEPS/sdk.tmp"
  tbd=$DEPS/sdk.tmp/iPhoneOS16.5.sdk/System/Library/Frameworks/CoreML.framework/CoreML.tbd
  [ "$(grep -c 'objc-classes:    \[ ' "$tbd")" = 1 ] || { echo "CoreML.tbd is not the expected stub" >&2; exit 1; }
  sed -i 's/objc-classes:    \[ /objc-classes:    [ MLComputePlan, MLOptimizationHints, /' "$tbd"
  mkdir -p "$DEPS/sdk" && mv "$DEPS/sdk.tmp/iPhoneOS16.5.sdk" "$SDK" && rmdir "$DEPS/sdk.tmp"
fi

# sherpa-onnx's iOS build (static), and the arm64 slice of the onnxruntime it ships with.
if [ ! -f "$DEPS/sherpa/ort-arm64.a" ]; then
  fetch https://huggingface.co/csukuangfj2/sherpa-onnx-libs/resolve/36a80f6039f7bf0a45d0be9a420e90ff998b01e5/sherpa-onnx-v1.13.4-ios.tar.bz2 \
    e03602895eee89aaac143848fa545f40f21376599e9116078e308c3b9b783199 "$DEPS/dl/sherpa-onnx-v1.13.4-ios.tar.bz2"
  rm -rf "$DEPS/sherpa" && mkdir -p "$DEPS/sherpa"
  tar -xjf "$DEPS/dl/sherpa-onnx-v1.13.4-ios.tar.bz2" -C "$DEPS/sherpa"
  llvm-lipo -thin arm64 "$DEPS/sherpa/build-ios/ios-onnxruntime/1.27.0/onnxruntime.xcframework/ios-arm64/onnxruntime.framework/onnxruntime" \
    -output "$DEPS/sherpa/ort-arm64.a"
fi

# libcrypto (OpenSSL) and libssh2 for tunnel.c, cross-built with the same clang and SDK.
SSH=$DEPS/ssh
if [ ! -f "$SSH/lib/libssh2.a" ]; then
  fetch https://github.com/openssl/openssl/releases/download/openssl-3.6.5/openssl-3.6.5.tar.gz \
    a2157c2830efdec3788939b00c9b0638306d3f0bbb76dc4832ee503bb397df98 "$DEPS/dl/openssl-3.6.5.tar.gz"
  fetch https://www.libssh2.org/download/libssh2-1.11.1.tar.gz \
    d9ec76cbe34db98eec3539fe2c899d26b0c837cb3eb466a56b0f109cabf658f7 "$DEPS/dl/libssh2-1.11.1.tar.gz"
  rm -rf "$SSH" && mkdir -p "$SSH/src" "$SSH/lib" "$SSH/include"
  tar -xf "$DEPS/dl/openssl-3.6.5.tar.gz" -C "$SSH/src"
  tar -xf "$DEPS/dl/libssh2-1.11.1.tar.gz" -C "$SSH/src"
  OSSL=$SSH/src/openssl-3.6.5 LSSH=$SSH/src/libssh2-1.11.1
  # ios64-cross reads the SDK as $CROSS_TOP/SDKs/$CROSS_SDK, at make time too; the trailing flag overrides its iOS 7 minimum
  mkdir -p "$SSH/xc/SDKs" && ln -s "$SDK" "$SSH/xc/SDKs/iPhoneOS.sdk"
  (cd "$OSSL" && export CROSS_TOP=$SSH/xc CROSS_SDK=iPhoneOS.sdk &&
    CC="clang -target arm64-apple-ios16.0" AR=llvm-ar RANLIB=llvm-ranlib perl ./Configure ios64-cross \
      no-shared no-asm no-tests no-docs no-engine no-module no-async -mios-version-min=16.0 >/dev/null &&
    make -j"$(nproc)" build_generated >/dev/null && make -j"$(nproc)" libcrypto.a >/dev/null)
  cp "$OSSL/libcrypto.a" "$SSH/lib/"
  cp -r "$OSSL/include/openssl" "$SSH/include/"
  cat > "$SSH/libssh2_config.h" <<'EOF'
#define HAVE_UNISTD_H
#define HAVE_INTTYPES_H
#define HAVE_SYS_SELECT_H
#define HAVE_SYS_UIO_H
#define HAVE_SYS_SOCKET_H
#define HAVE_SYS_IOCTL_H
#define HAVE_SYS_TIME_H
#define HAVE_SYS_UN_H
#define HAVE_ARPA_INET_H
#define HAVE_NETINET_IN_H
#define HAVE_GETTIMEOFDAY
#define HAVE_STRTOLL
#define HAVE_SNPRINTF
#define HAVE_MEMSET_S
/* libssh2's CMake leaves poll() out on Apple systems; select() serves its blocking waits there */
#define HAVE_SELECT
#define HAVE_O_NONBLOCK
EOF
  objs=()
  for f in $(sed -n '/^CSOURCES/,/^$/p' "$LSSH/src/Makefile.inc" | grep -oE '[a-z0-9_-]+\.c'); do
    clang -target arm64-apple-ios16.0 -isysroot "$SDK" -O2 -DHAVE_CONFIG_H -DLIBSSH2_OPENSSL -D__STDC_WANT_LIB_EXT1__=1 \
      -I "$SSH" -I "$SSH/include" -I "$LSSH/include" -c "$LSSH/src/$f" -o "$SSH/src/${f%.c}.o"
    objs+=("$SSH/src/${f%.c}.o")
  done
  llvm-ar rcs "$SSH/lib/libssh2.a.part" "${objs[@]}"
  cp "$LSSH/include/"*.h "$SSH/include/"
  mv "$SSH/lib/libssh2.a.part" "$SSH/lib/libssh2.a"
fi

# The models.json entries with an "hf" repo: each listed file, at the pinned revision.
jq -r '.[] | select(.hf) | . as $m | .sha256 | to_entries[] | [$m.id, $m.hf, $m.revision, .key, .value] | @tsv' "$HERE/models.json" |
  while IFS=$'\t' read -r id repo rev file sum; do
    mkdir -p "$DEPS/models/$id"
    fetch "https://huggingface.co/$repo/resolve/$rev/$file" "$sum" "$DEPS/models/$id/$file"
  done
echo "deps ready in $DEPS"
