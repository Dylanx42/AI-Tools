#!/bin/zsh
set -euo pipefail
cd "${0:A:h}"
mkdir -p .build/module-cache
/usr/bin/swiftc -parse-as-library -D REGRESSION -import-objc-header Sources/DHCP.h \
  -target "$(/usr/bin/uname -m)-apple-macosx13.0" -module-cache-path .build/module-cache \
  -framework Cocoa -framework SwiftUI -framework Charts -framework Network -framework SystemConfiguration -framework Security \
  Sources/*.swift Tests/*.swift -o .build/menu-regressions
.build/menu-regressions "$@"
