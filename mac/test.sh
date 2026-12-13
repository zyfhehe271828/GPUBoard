#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
staging="$(mktemp -d "${TMPDIR:-/tmp}/GPUBoardTests.XXXXXXXX")"
trap 'rm -rf "$staging"' EXIT
xcrun swiftc -module-cache-path "$staging/cache" -parse-as-library \
    ../ios/GPUBoard/GPUIdleMonitor.swift AlertEngine.swift PushService.swift NotificationIcon.swift Tests/AlertTests.swift \
    -o "$staging/AlertTests"
"$staging/AlertTests"
