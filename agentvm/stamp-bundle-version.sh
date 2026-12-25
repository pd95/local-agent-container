#!/bin/bash
set -euo pipefail

project="$1"
output="$2"
version="$(cat "$project/../VERSION")"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "Expected major.minor.patch in VERSION" >&2; exit 1; }

if [[ $# == 3 ]]; then
  # Manager depends on the Guest target. Use its actual build, including on incremental builds.
  guest="$3"
  [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$guest")" == "$version" ]] ||
    { echo "Guest version differs from VERSION" >&2; exit 1; }
  build="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$guest")"
else
  # Reserve each number atomically. A canceled build may leave a gap, but never a stale lock.
  reservations="$project/.build/AgentVM-build-numbers"
  mkdir -p "$reservations"
  last="$(ls -1 "$reservations" | sort -n | tail -n 1)"
  build=$((${last:-0} + 1))
  until mkdir "$reservations/$build" 2>/dev/null; do
    [[ -d "$reservations/$build" ]] || { echo "Could not reserve build $build" >&2; exit 1; }
    build=$((build + 1))
  done
fi
[[ "$build" =~ ^[1-9][0-9]*$ ]] || { echo "Invalid AgentVM build number" >&2; exit 1; }

mkdir -p "$(dirname "$output")"
cat > "$output" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key>
  <string>\$(PRODUCT_BUNDLE_IDENTIFIER)</string>
  <key>CFBundleExecutable</key>
  <string>\$(EXECUTABLE_NAME)</string>
  <key>CFBundleName</key>
  <string>\$(PRODUCT_NAME)</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleDevelopmentRegion</key>
  <string>\$(DEVELOPMENT_LANGUAGE)</string>
  <key>LSMinimumSystemVersion</key>
  <string>\$(MACOSX_DEPLOYMENT_TARGET)</string>
  <key>CFBundleShortVersionString</key>
  <string>$version</string>
  <key>CFBundleVersion</key>
  <string>$build</string>
EOF
if [[ $# == 2 ]]; then
  cat >> "$output" <<'EOF'
  <key>LSUIElement</key>
  <true/>
  <key>NSAppleEventsUsageDescription</key>
  <string>$(INFOPLIST_KEY_NSAppleEventsUsageDescription)</string>
EOF
fi
cat >> "$output" <<'EOF'
</dict>
</plist>
EOF
