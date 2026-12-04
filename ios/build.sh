#!/bin/bash
# Build the full Horizon iOS shell or engine app.
#
# The standalone legacy launcher UI is built by ios/build-launcher.sh.
# This script builds the complete launcher or a custom engine-linked entrypoint.
#
# Inputs:
#   HORIZON_DIR       checkout of horizon-rust/horizon with horizon-ios added
#   CARGO_TARGET_DIR  cargo target directory (default: $HORIZON_DIR/target)
#   APP_NAME          app/executable name (default: NCLR)
#   MAIN_SOURCE       Objective-C entry source (default: $ROOT/ios/main_l1.m)
#   BUNDLE_ID         CFBundleIdentifier (default: cn.mcfhm.launcher)
#   DISPLAY_NAME      Home-screen name (default: 繁花梦)
#   IPA_NAME          output IPA name (default: ${APP_NAME}-dev-unsigned.ipa)
#   BUILD_DIR         app build directory (default: $ROOT/build)
#   DIST_DIR          IPA output directory (default: $ROOT/dist)
#   BUILD_NUMBER      CFBundleVersion (default: UTC timestamp)
#   SDK_NAME          iphoneos (default) or iphonesimulator
#   ARCH              arm64 (default), or x86_64 for the simulator
#   IPHONEOS_DEPLOYMENT_TARGET  minimum OS version (default: 15.0)
#   SHIP_BUNDLE       ship.hzr3 to place in the app for first-run assembly
#                     (default: $ROOT/ship.hzr3 when present)
#   WASM_STD          horizon-wasm-std.wasm placed beside the executable
#                     (optional; wasm mods refuse to load without it)
set -euxo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HORIZON_DIR="${HORIZON_DIR:-/tmp/horizon}"
TARGET_DIR="${CARGO_TARGET_DIR:-$HORIZON_DIR/target}"
BUILD_NUMBER="${BUILD_NUMBER:-$(date -u +%Y%m%d%H%M)}"
PROFILE="${PROFILE:-release}"
APP_NAME="${APP_NAME:-NCLR}"
MAIN_SOURCE="${MAIN_SOURCE:-$ROOT/ios/main_l1.m}"
BUNDLE_ID="${BUNDLE_ID:-cn.mcfhm.launcher}"
DISPLAY_NAME="${DISPLAY_NAME:-繁花梦}"
IPA_NAME="${IPA_NAME:-${APP_NAME}-dev-unsigned.ipa}"
SHIP_BUNDLE="${SHIP_BUNDLE-}"
INFO_PLIST="${INFO_PLIST:-$ROOT/ios/Info.plist}"
RESOURCE_DIR="${RESOURCE_DIR:-}"
ICON_DIR="${ICON_DIR:-$ROOT/ios/icons}"
OUT="${BUILD_DIR:-$ROOT/build}"
APP="$OUT/$APP_NAME.app"
DIST="${DIST_DIR:-$ROOT/dist}"

source "$ROOT/scripts/ios-swift-support.sh"
nclr_configure_ios_toolchain
test -f "$MAIN_SOURCE"
if nclr_uses_swift_sidebar "$MAIN_SOURCE"; then
    bash "$ROOT/scripts/check-launcher-source.sh" "$MAIN_SOURCE"
fi

STATIC_LIB="$TARGET_DIR/$RUST_TARGET/$PROFILE/libhorizon_ios.a"
test -f "$STATIC_LIB"

rm -rf "$OUT" "$DIST"
mkdir -p "$APP" "$DIST"

nclr_compile_ios_sources "$MAIN_SOURCE" "$OUT/Objects"

"${IOS_LINKER[@]}" \
    -Xlinker -stack_size -Xlinker 0xA000000 \
    -Xlinker -rpath -Xlinker @executable_path/Frameworks \
    -framework UIKit \
    -framework Foundation \
    -framework CoreFoundation \
    -framework CoreGraphics \
    -framework CoreImage \
    -framework Metal \
    -framework QuartzCore \
    -framework Security \
    -framework AuthenticationServices \
    -framework SafariServices \
    -framework IOKit \
    -framework AudioToolbox \
    -framework CoreAudio \
    -framework AVFoundation \
    -framework SceneKit \
    -framework CoreMotion \
    -framework CoreHaptics \
    -framework GameController \
    "${IOS_OBJECTS[@]}" \
    "$STATIC_LIB" \
    -o "$APP/$APP_NAME"

cp "$INFO_PLIST" "$APP/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NUMBER" "$APP/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $BUNDLE_ID" "$APP/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleExecutable $APP_NAME" "$APP/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleName $APP_NAME" "$APP/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName $DISPLAY_NAME" "$APP/Info.plist"
/usr/libexec/PlistBuddy -c "Set :MinimumOSVersion $IPHONEOS_DEPLOYMENT_TARGET" "$APP/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleSupportedPlatforms:0 $BUNDLE_PLATFORM" "$APP/Info.plist"

if [ -f "$ROOT/ios/Agreement.txt" ]; then
    cp "$ROOT/ios/Agreement.txt" "$APP/Agreement.txt"
fi

# The engine app looks for a prepared resource tree in its bundle. It stays
# empty in the development package: Mojang assets are never bundled.
mkdir -p "$APP/horizon-client/26.3"

if [ -n "${RESOURCE_DIR:-}" ]; then
    test -f "$RESOURCE_DIR/horizon-resources.json"
    cp -R "$RESOURCE_DIR/"* "$APP/horizon-client/26.3/"
fi

# Compile the shared AppIcon asset catalog before signing.
bash "$ROOT/ios/compile-app-icon.sh" "$APP" "$OUT" "$ICON_DIR"

# The shipped table bundle sits at the app root, where the shell looks it up by
# name (pathForResource:@"ship" ofType:@"hzr3"). With it, a first run needs no
# computer: the app downloads its own copy from Mojang and assembles around it.
# Leave SHIP_BUNDLE unset for a build that carries no derived data at all.
if [ -n "${SHIP_BUNDLE:-}" ]; then
    test -f "$SHIP_BUNDLE"
    cp "$SHIP_BUNDLE" "$APP/ship.hzr3"
    ls -lh "$APP/ship.hzr3"
fi

# The wasm loader finds one or more std members beside the executable.
if [ -n "${WASM_STD_DIR:-}" ]; then
    test -d "$WASM_STD_DIR"
    mkdir -p "$APP/horizon-wasm-std"
    cp "$WASM_STD_DIR/"*.wasm "$APP/horizon-wasm-std/"
    ls -lh "$APP/horizon-wasm-std/"
fi
if [ -n "${WASM_STD:-}" ]; then
    test -f "$WASM_STD"
    cp "$WASM_STD" "$APP/horizon-wasm-std.wasm"
    ls -lh "$APP/horizon-wasm-std.wasm"
fi

if nclr_uses_swift_sidebar "$MAIN_SOURCE"; then
    nclr_embed_swift_runtime "$APP" "$APP_NAME"
fi

# 签名：默认 ad-hoc（任何人都能用自己的证书重签）；要用企业证书直接分发，就传
#   CODE_SIGN_IDENTITY="iPhone Distribution: XXX (TEAMID)"
#   PROVISIONING_PROFILE=/path/to/enterprise.mobileprovision
#   ENTITLEMENTS=/path/to/app.entitlements（可选）
# 企业签给的是分发渠道，不会带来 JIT 能力——iOS 上第三方 App 一律不能 JIT，
# wasm 模组仍旧走 pulley 解释器。
CODE_SIGN_IDENTITY="${CODE_SIGN_IDENTITY:--}"
ENTITLEMENTS="${ENTITLEMENTS:-}"
PROVISIONING_PROFILE="${PROVISIONING_PROFILE:-}"

if [ -n "$PROVISIONING_PROFILE" ]; then
    test -f "$PROVISIONING_PROFILE"
    cp "$PROVISIONING_PROFILE" "$APP/embedded.mobileprovision"
fi

SIGN_ARGS=(--force --sign "$CODE_SIGN_IDENTITY" --timestamp=none)
if [ "$CODE_SIGN_IDENTITY" != "-" ] && [ -n "$ENTITLEMENTS" ]; then
    test -f "$ENTITLEMENTS"
    SIGN_ARGS+=(--entitlements "$ENTITLEMENTS")
fi
# 顺序照 Apple 的要求：先 Frameworks 里的 dylib，再主可执行文件，最后整个 bundle。
for framework_lib in "$APP/Frameworks/"*.dylib; do
    [ -f "$framework_lib" ] || continue
    codesign "${SIGN_ARGS[@]}" "$framework_lib"
done
codesign "${SIGN_ARGS[@]}" "$APP/$APP_NAME"
codesign "${SIGN_ARGS[@]}" "$APP"
echo "signed with: $CODE_SIGN_IDENTITY"

mkdir -p "$OUT/Payload"
cp -R "$APP" "$OUT/Payload/"
(cd "$OUT" && zip -qry "$DIST/$IPA_NAME" Payload)

echo "--- artifact ---"
echo "entrypoint: $MAIN_SOURCE"
ls -lh "$DIST/$IPA_NAME"
shasum -a 256 "$DIST/$IPA_NAME"
echo "--- app ---"
file "$APP/$APP_NAME"
plutil -p "$APP/Info.plist" | head -40
unzip -l "$DIST/$IPA_NAME" | head -30