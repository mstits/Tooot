#!/bin/bash
set -e

APP_NAME="ToooT.app"
APP_VERSION="2.0.1"
# Bundle identifier + exported .mad UTI. The UTI declared here is the source
# of truth — the save panel in TrackerWorkspace.swift references MAD_UTI.
BUNDLE_ID="com.tooot.ToooT"
MAD_UTI="${BUNDLE_ID}.mad"

# By default we ship the release build; pass DEBUG=1 to bundle the debug
# binary for local smoke-testing. Pass DISABLE_SANDBOX=1 in environments
# where SwiftPM sandboxing is unavailable (adds --disable-sandbox so the
# flags match the build that produced the binary).
SWIFT_BUILD_FLAGS=(-c release)
if [ -n "$DEBUG" ]; then
    SWIFT_BUILD_FLAGS=(-c debug)
fi
if [ -n "$DISABLE_SANDBOX" ]; then
    SWIFT_BUILD_FLAGS+=(--disable-sandbox)
fi

# Never hardcode .build/<triple>/... — the triple varies across toolchains.
# Resolve the binary directory from the build system itself.
BIN_DIR="$(swift build --show-bin-path "${SWIFT_BUILD_FLAGS[@]}")"
EXECUTABLE="$BIN_DIR/ProjectToooTApp"

if [ ! -f "$EXECUTABLE" ]; then
    echo "Executable not found at $EXECUTABLE. Building..."
    # Guard the build so the hint below actually prints under `set -e` —
    # an unguarded failure would abort the script before reaching it.
    if ! swift build "${SWIFT_BUILD_FLAGS[@]}"; then
        echo "error: swift build failed." >&2
        echo "       (full Xcode is required: Command Line Tools ship the macOS SDK," >&2
        echo "        but not the SwiftUI macro plugins, so the ToooT_UI tier cannot build)." >&2
        exit 1
    fi
    BIN_DIR="$(swift build --show-bin-path "${SWIFT_BUILD_FLAGS[@]}")"
    EXECUTABLE="$BIN_DIR/ProjectToooTApp"
fi

if [ ! -f "$EXECUTABLE" ]; then
    echo "error: executable still not found at $EXECUTABLE." >&2
    echo "       bundle.sh must run after a successful build — try:" >&2
    echo "         swift build ${SWIFT_BUILD_FLAGS[*]}" >&2
    echo "       (full Xcode is required: Command Line Tools ship the macOS SDK," >&2
    echo "        but not the SwiftUI macro plugins, so the ToooT_UI tier cannot build)." >&2
    exit 1
fi

echo "Creating bundle structure..."
mkdir -p "$APP_NAME/Contents/MacOS"
mkdir -p "$APP_NAME/Contents/Resources"

echo "Copying executable..."
cp "$EXECUTABLE" "$APP_NAME/Contents/MacOS/ToooT"

echo "Creating Info.plist..."
cat << PLIST > "$APP_NAME/Contents/Info.plist"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>ToooT</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleName</key>
    <string>ToooT</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>$APP_VERSION</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>ToooT requires microphone access to record audio.</string>
    <key>NSScreenCaptureUsageDescription</key>
    <string>ToooT requires screen capture access to record its output.</string>
    <key>NSCameraUsageDescription</key>
    <string>ToooT requires camera access for certain features.</string>

    <!-- Declare .mad as a native document type so Finder double-click opens ToooT,
         Quick Look can preview it, and Spotlight knows about the extension.
         mdimporter plugin for actual rich content indexing is a follow-up. -->
    <key>CFBundleDocumentTypes</key>
    <array>
      <dict>
        <key>CFBundleTypeName</key><string>ToooT Project</string>
        <key>CFBundleTypeRole</key><string>Editor</string>
        <key>LSHandlerRank</key><string>Owner</string>
        <key>LSItemContentTypes</key>
        <array><string>${MAD_UTI}</string></array>
      </dict>
    </array>

    <key>UTExportedTypeDeclarations</key>
    <array>
      <dict>
        <key>UTTypeIdentifier</key><string>${MAD_UTI}</string>
        <key>UTTypeDescription</key><string>ToooT Project (MAD)</string>
        <key>UTTypeConformsTo</key>
        <array><string>public.data</string><string>public.content</string></array>
        <key>UTTypeTagSpecification</key>
        <dict>
          <key>public.filename-extension</key><array><string>mad</string></array>
          <key>public.mime-type</key><array><string>application/x-tooot-mad</string></array>
        </dict>
      </dict>
    </array>
</dict>
</plist>
PLIST

echo "Codesigning app bundle..."
codesign --force --deep --sign - "$APP_NAME"

echo "App bundle created and signed at $APP_NAME"
