#!/bin/bash
# 编译 LCTweakTemplate 并打包成单个 .framework（arm64 iOS，无需 Mac，用 xtool 的 Darwin SDK）
# 新版 TweakLoader 已无「第二个条目」要求：单个 dylib/framework
# 放进 Tweaks 或 Tweaks/UIAddOns 即可加载，不用再凑第二个条目。
# framework 打包保留作兼容旧版/导入习惯，裸 dylib 同样可直接导入。
# 改名：改 OUTPUT 即可
set -euo pipefail
cd "$(dirname "$0")"

OUTPUT="${OUTPUT:-LCTweakTemplate.dylib}"
MIN_IOS="${MIN_IOS:-16.0}"

XT="$HOME/workspace/xtool"
SDK="$XT/home/.swiftpm/swift-sdks/darwin.artifactbundle/Developer/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS.sdk"
CLANG="$XT/swift-toolchain/usr/bin/clang"
LD="$XT/home/.swiftpm/swift-sdks/darwin.artifactbundle/toolset/bin/ld64.lld"

SOURCES=(
  Sources/LCTMain.m
  Sources/LCTCore.m
  Sources/LCTFloatingButton.m
  Sources/Modules/LCTUpdateModule.m
)

NAME="${OUTPUT%.dylib}"
NAME="$(basename "$NAME")"
# 版本号单一来源：Sources/LCTCore.h 的 LCT_VERSION
VERSION="$(sed -n 's/^#define LCT_VERSION @"\(.*\)"/\1/p' Sources/LCTCore.h)"
VERSION="${VERSION:-1.0.0}"
echo "version: $VERSION"

"$CLANG" -target "arm64-apple-ios${MIN_IOS}" -isysroot "$SDK" \
  -fobjc-arc -O2 -shared -fuse-ld="$LD" \
  -Wl,-platform_version,ios,${MIN_IOS},27.1 \
  -Wl,-install_name,@rpath/${NAME}.framework/${NAME} \
  -framework Foundation -framework UIKit -framework CoreGraphics -framework QuartzCore -lz \
  -o "$OUTPUT" "${SOURCES[@]}"

echo "built: $OUTPUT"
file "$OUTPUT"

# ---- 打包单个 .framework ----
FW="${NAME}.framework"
rm -rf "$FW"
mkdir -p "$FW"
cp "$OUTPUT" "$FW/$NAME"
chmod +x "$FW/$NAME"
cat > "$FW/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>en</string>
	<key>CFBundleExecutable</key>
	<string>${NAME}</string>
	<key>CFBundleIdentifier</key>
	<string>com.example.$(echo "$NAME" | tr '[:upper:]' '[:lower:]')</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>${NAME}</string>
	<key>CFBundlePackageType</key>
	<string>FMWK</string>
	<key>CFBundleShortVersionString</key>
	<string>${VERSION}</string>
	<key>CFBundleVersion</key>
	<string>${VERSION}</string>
	<key>MinimumOSVersion</key>
	<string>${MIN_IOS}</string>
</dict>
</plist>
EOF

ZIP_OUT="${ZIP_OUT:-$HOME/workspace/your_files/${NAME}.framework.zip}"
mkdir -p "$(dirname "$ZIP_OUT")"
rm -f "$ZIP_OUT"
zip -r -q "$ZIP_OUT" "$FW"
echo "framework: $FW/"
ls -l "$FW"
echo "zip: $ZIP_OUT"
unzip -l "$ZIP_OUT"
