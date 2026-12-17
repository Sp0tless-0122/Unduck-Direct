#!/bin/bash
set -eu
cd "$(dirname "$0")"
if [ "${1:-}" != "--built" ]; then bash build-local.sh; fi
APP="dist/Unduck Direct.app"
C="$APP/Contents"
mkdir -p "$C/MacOS" "$C/Resources"
cp .build/release/DuckAudioApp "$C/MacOS/UnduckDirect"
cp assets/UnduckPro.icns "$C/Resources/Direct.icns"
cp LICENSE "$C/Resources/LICENSE"
cat > "$C/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>UnduckDirect</string>
<key>CFBundleIdentifier</key><string>local.unduck.direct</string>
<key>CFBundleName</key><string>Unduck Direct</string>
<key>CFBundleDisplayName</key><string>Unduck Direct</string>
<key>CFBundleIconFile</key><string>Direct</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.2.0</string>
<key>CFBundleVersion</key><string>3</string>
<key>CFBundleDevelopmentRegion</key><string>zh-Hans</string>
<key>LSMinimumSystemVersion</key><string>15.0</string>
<key>LSUIElement</key><true/>
<key>NSAudioCaptureUsageDescription</key><string>仅在你开启单独调音或进入通话模式时实时处理应用声音，解除音频闪避。不会保存或上传音频。</string>
<key>NSHumanReadableCopyright</key><string>Derived from Unduck Pro 2.3 · Copyright © 2026 MrRockySL · MIT</string>
</dict></plist>
PLIST
plutil -lint "$C/Info.plist"
codesign --force --sign - --identifier local.unduck.direct "$APP"
codesign --verify --strict --deep --verbose=2 "$APP"
lipo -archs "$C/MacOS/UnduckDirect"
