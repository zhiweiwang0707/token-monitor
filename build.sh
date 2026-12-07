#!/usr/bin/env bash
# ./build.sh        编译 release，打包成 ~/Applications/TokenMonitor.app，签名并启动
# ./build.sh test   跑测试（只装了 Command Line Tools 时要手动指 Testing 框架的位置）
set -euo pipefail
cd "$(dirname "$0")"
DEV=/Library/Developer/CommandLineTools/Library/Developer

if [[ "${1:-}" == "test" ]]; then
  exec swift test -Xswiftc -F -Xswiftc "$DEV/Frameworks" \
    -Xlinker -rpath -Xlinker "$DEV/Frameworks" -Xlinker -rpath -Xlinker "$DEV/usr/lib"
fi

swift build -c release
APP="$HOME/Applications/TokenMonitor.app"
pkill -x TokenMonitor 2>/dev/null || true
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp .build/release/TokenMonitor "$APP/Contents/MacOS/TokenMonitor"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>local.token-monitor</string>
  <key>CFBundleName</key><string>TokenMonitor</string>
  <key>CFBundleDisplayName</key><string>Token Monitor</string>
  <key>CFBundleExecutable</key><string>TokenMonitor</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
</dict></plist>
PLIST
codesign --force --sign - "$APP"
open "$APP"
echo "已安装并启动：$APP"
