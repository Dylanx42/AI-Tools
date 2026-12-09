#!/bin/zsh
set -euo pipefail
PROJECT_DIR="${0:A:h}"
APP_DIR="$PROJECT_DIR/dist/IP 快捷设置.app"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources" "$PROJECT_DIR/.build/module-cache"
/usr/bin/swiftc -parse-as-library -target "$(/usr/bin/uname -m)-apple-macosx13.0" -import-objc-header "$PROJECT_DIR/Sources/DHCP.h" -O -module-cache-path "$PROJECT_DIR/.build/module-cache" -framework Cocoa -framework SwiftUI -framework Charts -framework Network -framework SystemConfiguration -framework Security "$PROJECT_DIR"/Sources/*.swift -o "$APP_DIR/Contents/MacOS/IPSwitcher"
/bin/cp "$PROJECT_DIR/Info.plist" "$APP_DIR/Contents/Info.plist"
/bin/cp "$PROJECT_DIR/Resources/AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"
printf 'APPL????' > "$APP_DIR/Contents/PkgInfo"
/usr/bin/codesign --force --deep --sign - "$APP_DIR"
echo "$APP_DIR"
