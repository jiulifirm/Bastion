#!/bin/bash
set -euo pipefail

project_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
app_dir="${1:-$project_dir/.build/Bastion.app}"

swift build --package-path "$project_dir" -c release --product Bastion -Xswiftc -warnings-as-errors
binary_dir="$(swift build --package-path "$project_dir" -c release --show-bin-path)"
mkdir -p "$app_dir/Contents/MacOS"
cp "$binary_dir/Bastion" "$app_dir/Contents/MacOS/Bastion"
mkdir -p "$app_dir/Contents/Resources/browser"
cp "$project_dir/assets/Bastion.icns" "$app_dir/Contents/Resources/Bastion.icns"
node "$project_dir/scripts/build-extension.mjs" "$app_dir/Contents/Resources/ego-extension"
for file in portal-bridge.js ego-forward.mjs login-form.mjs ego-login.mjs bridge-crypto.mjs mysql-resources.mjs; do
	cp "$project_dir/browser/$file" "$app_dir/Contents/Resources/browser/$file"
done
cat >"$app_dir/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>io.github.jiulifirm.bastion</string>
  <key>CFBundleName</key><string>Bastion</string>
  <key>CFBundleExecutable</key><string>Bastion</string>
  <key>CFBundleIconFile</key><string>Bastion.icns</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleVersion</key><string>0.1.0</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSAppTransportSecurity</key><dict>
    <key>NSExceptionDomains</key><dict>
      <key>bastion.example.com</key><dict>
        <key>NSExceptionAllowsInsecureHTTPLoads</key><true/>
        <key>NSExceptionMinimumTLSVersion</key><string>TLSv1.2</string>
        <key>NSExceptionRequiresForwardSecrecy</key><true/>
      </dict>
      <key>bastion-internal.example.com</key><dict>
        <key>NSExceptionAllowsInsecureHTTPLoads</key><true/>
        <key>NSExceptionMinimumTLSVersion</key><string>TLSv1.2</string>
        <key>NSExceptionRequiresForwardSecrecy</key><true/>
      </dict>
    </dict>
  </dict>
  <key>NSAppleEventsUsageDescription</key><string>在用户确认后正常退出并重新打开 DataGrip，以保存堡垒机连接。</string>
  <key>CFBundleURLTypes</key><array><dict>
    <key>CFBundleURLName</key><string>io.github.jiulifirm.bastion.sso</string>
    <key>CFBundleTypeRole</key><string>Viewer</string>
    <key>CFBundleURLSchemes</key><array><string>ssosecdb</string></array>
  </dict></array>
</dict></plist>
PLIST
codesign --force --sign - "$app_dir"
codesign --verify --deep --strict "$app_dir"
printf '%s\n' "$app_dir"
