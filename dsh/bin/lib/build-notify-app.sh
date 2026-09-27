#!/bin/bash
# ~/.files/dsh/bin/lib/build-notify-app.sh
# 编译 / 安装「Kagemusha Notify」宿主 App（先生 2026-09-26 令：通知要能点击看详情、按等级换人格；2026-09-27 先生令：名称一律英文）
# 源：lib/KagemushaNotify.swift    产物：~/Applications/Kagemusha Notify.app
# 用法：bash ~/.files/dsh/bin/lib/build-notify-app.sh
set -euo pipefail

SRC="$HOME/.files/dsh/bin/lib/KagemushaNotify.swift"
APP="$HOME/Applications/Kagemusha Notify.app"
BIN="$APP/Contents/MacOS/KagemushaNotify"

[ -f "$SRC" ] || { echo "❌ 缺少源码 $SRC"; exit 1; }
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

echo "→ 编译 Swift（约 10–30s）…"
swiftc -O -o "$BIN" "$SRC" -framework AppKit -framework UserNotifications

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Kagemusha Notify</string>
  <key>CFBundleDisplayName</key><string>Kagemusha Notify</string>
  <key>CFBundleExecutable</key><string>KagemushaNotify</string>
  <key>CFBundleIdentifier</key><string>com.lijc.kagemusha.notify</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>CFBundleIconFile</key><string>applet</string>
  <key>LSMinimumSystemVersion</key><string>12.0</string>
  <key>LSUIElement</key><true/>
  <key>NSUserNotificationAlertStyle</key><string>alert</string>
</dict>
</plist>
PLIST

cp /System/Library/CoreServices/CoreTypes.bundle/Contents/Resources/AlertNoteIcon.icns \
   "$APP/Contents/Resources/applet.icns" 2>/dev/null || true

# 未签名 App 的通知权限会被系统拒绝 → 至少做 ad-hoc 签名
if codesign --force --deep --sign - "$APP" >/dev/null 2>&1; then
  echo "→ ad-hoc 签名完成"
else
  echo "⚠️ codesign 失败，通知可能被系统拒绝（此时 notify.sh 会自动回落到 osascript 横幅）"
fi

LSR="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
[ -x "$LSR" ] && "$LSR" -f "$APP" >/dev/null 2>&1 || true

echo "✅ 已安装：$APP"
echo "   冒烟：'$BIN' show --hash \$(tail -1 ~/.dsh/logs/notify-events.jsonl | jq -r .hash)"
