#!/bin/sh
# Builds OvisWireGuard.xcframework (wireguard-go in the app, go/libwg) for iPhones and Apple-silicon simulators.
# Needs Go and Xcode. The framework is a build product: not committed.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
out="$here/build"
rm -rf "$out" "$here/OvisWireGuard.xcframework"
mkdir -p "$out"

build() { # sdk, GOOS, target triple, folder
	sdk_path=$(xcrun --sdk "$1" --show-sdk-path)
	clang=$(xcrun --sdk "$1" --find clang)
	mkdir -p "$out/$4"
	(cd "$here/go" && CGO_ENABLED=1 GOOS="$2" GOARCH=arm64 CC="$clang" \
		CGO_CFLAGS="-isysroot $sdk_path -target $3 -fembed-bitcode-marker" \
		CGO_LDFLAGS="-isysroot $sdk_path -target $3" \
		go build -trimpath -ldflags="-s -w" -buildmode=c-archive -o "$out/$4/libwg.a" ./libwg)
	mkdir -p "$out/$4/include"
	mv "$out/$4/libwg.h" "$out/$4/include/libwg.h"
	cat > "$out/$4/include/module.modulemap" <<'MAP'
module OvisWireGuardC {
    header "libwg.h"
    link "resolv"
    export *
}
MAP
}

build iphoneos ios arm64-apple-ios16.0 ios
build iphonesimulator ios arm64-apple-ios16.0-simulator sim

xcodebuild -create-xcframework \
	-library "$out/ios/libwg.a" -headers "$out/ios/include" \
	-library "$out/sim/libwg.a" -headers "$out/sim/include" \
	-output "$here/OvisWireGuard.xcframework"
echo "built $here/OvisWireGuard.xcframework"
