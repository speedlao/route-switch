#!/usr/bin/env bash
# 构建 RouteSwitch.app：swift build → 组装 .app bundle → ad-hoc 签名
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release

APP="dist/RouteSwitch.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cp .build/release/RouteSwitch "$APP/Contents/MacOS/RouteSwitch"
cp Resources/Info.plist       "$APP/Contents/Info.plist"

# ad-hoc 签名：本机运行足够，且让 osascript 授权框能显示正常的应用名
codesign --force --deep --sign - "$APP"

echo "✅ Built: $(pwd)/$APP"
echo "   运行:  open $APP"
