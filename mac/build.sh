#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
out="${1:-build}"
staging="$(mktemp -d "${TMPDIR:-/tmp}/GPUBoardBuild.XXXXXXXX")"
trap 'rm -rf "$staging"' EXIT
app="$staging/显卡提醒.app"
iconset="$staging/AppIcon.iconset"
icon="../ios/GPUBoard/Assets.xcassets/AppIcon.appiconset/AppIcon.png"
mkdir -p "$out" "$app/Contents/MacOS" "$app/Contents/Resources" "$iconset"
cp Info.plist "$app/Contents/Info.plist"
xcrun swiftc -O -parse-as-library -module-cache-path "$staging/cache" -target "$(uname -m)-apple-macosx13.0" \
    ../ios/GPUBoard/GPUIdleMonitor.swift AlertEngine.swift PushService.swift NotificationIcon.swift AlertStore.swift GPUBoardAlerts.swift \
    -o "$app/Contents/MacOS/GPUBoardAlerts"
for pixels in 16 32 128 256 512; do
    sips -z "$pixels" "$pixels" "$icon" --out "$iconset/icon_${pixels}x${pixels}.png" >/dev/null
    sips -z "$((2*pixels))" "$((2*pixels))" "$icon" --out "$iconset/icon_${pixels}x${pixels}@2x.png" >/dev/null
done
iconutil -c icns "$iconset" -o "$app/Contents/Resources/AppIcon.icns"
cp "$iconset/icon_256x256.png" "$app/Contents/Resources/NotificationIcon.png"
codesign --force --sign "${CODE_SIGN_IDENTITY:--}" "$app"
codesign --verify --strict "$app"
ditto --noextattr "$app" "$out/显卡提醒.app"
codesign --verify "$out/显卡提醒.app"
echo "$out/显卡提醒.app"
