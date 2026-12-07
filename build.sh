#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")"

APP_NAME="AutoCapturePDF"
BUNDLE_ID="com.autocapturepdf.app"
APP_BUNDLE="${APP_NAME}.app"
CONTENTS_DIR="${APP_BUNDLE}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
ARCH="$(uname -m)"

mkdir -p "$MACOS_DIR"

cat > "${CONTENTS_DIR}/Info.plist" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>ko</string>
    <key>CFBundleExecutable</key>
    <string>${APP_NAME}</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
EOF

SWIFT_SOURCES=(
    "Sources/AutoCapturePDF/Core/Models.swift"
    "Sources/AutoCapturePDF/Core/NativeServices.swift"
    "Sources/AutoCapturePDF/Core/CaptureEngine.swift"
    "Sources/AutoCapturePDF/UI/OverlaySelector.swift"
    "Sources/AutoCapturePDF/App/MainWindowController.swift"
    "Sources/AutoCapturePDF/App/main.swift"
)

echo "Compiling ${APP_NAME} (${ARCH}-apple-macosx13.0)..."
swiftc -O \
    -target "${ARCH}-apple-macosx13.0" \
    "${SWIFT_SOURCES[@]}" \
    -framework Cocoa \
    -framework ApplicationServices \
    -framework CoreGraphics \
    -framework ScreenCaptureKit \
    -o "${MACOS_DIR}/${APP_NAME}"

codesign --force --deep --sign - --identifier "${BUNDLE_ID}" "${APP_BUNDLE}"

echo "Build complete: ${MACOS_DIR}/${APP_NAME}"
