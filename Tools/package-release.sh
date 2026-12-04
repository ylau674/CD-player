#!/bin/bash
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "$0")/.." && pwd)"
PROJECT="$ROOT/CDPlayer.xcodeproj"
DERIVED_DATA="$ROOT/build/DerivedData/Release"
APP="$DERIVED_DATA/Build/Products/Release/CDPlayer.app"
PACKAGE_DIR="$ROOT/build/packages"
VERSION="1.7.0"
BUNDLE_ID="io.github.ylau674.CDPlayer"
ZIP="$PACKAGE_DIR/CDPlayer-$VERSION-macOS.zip"
SIGNING_IDENTITY="${SIGNING_IDENTITY:--}"

for tool in xcodegen xcodebuild codesign ditto shasum lipo; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "Required tool not found: $tool" >&2
        exit 1
    fi
done

cd "$ROOT"
xcodegen generate
# Swift package targets ignore project.yml's ARCHS, so set it for the whole build.
xcodebuild \
    -project "$PROJECT" \
    -scheme CDPlayer \
    -configuration Release \
    -derivedDataPath "$DERIVED_DATA" \
    ARCHS=arm64 \
    CODE_SIGN_IDENTITY="$SIGNING_IDENTITY" \
    build

if [[ ! -d "$APP" ]]; then
    echo "Release app was not produced at $APP" >&2
    exit 1
fi

APP_VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")
if [[ "$APP_VERSION" != "$VERSION" ]]; then
    echo "Expected app version $VERSION, found $APP_VERSION" >&2
    exit 1
fi

APP_ARCHS=$(lipo -archs "$APP/Contents/MacOS/CDPlayer")
if [[ "$APP_ARCHS" != "arm64" ]]; then
    echo "Expected an Apple silicon (arm64) only app, found: $APP_ARCHS" >&2
    exit 1
fi

APP_ID=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Contents/Info.plist")
if [[ "$APP_ID" != "$BUNDLE_ID" ]]; then
    echo "Expected bundle identifier $BUNDLE_ID, found $APP_ID" >&2
    exit 1
fi

# The vendored libhdcd's BSD licence requires its notices in binary distributions.
if ! grep -q 'Original HDCD decoder from foo_hdcd' "$APP/Contents/Resources/Credits.rtf" 2>/dev/null; then
    echo "Release app is missing the third-party notices in Credits.rtf." >&2
    exit 1
fi
if ! /usr/libexec/PlistBuddy -c 'Print :NSHumanReadableCopyright' "$APP/Contents/Info.plist" >/dev/null 2>&1; then
    echo "Release app is missing NSHumanReadableCopyright." >&2
    exit 1
fi

# Playback refuses to start without the CD provider sealed into the app's signature.
PLUGIN="$APP/Contents/PlugIns/CDAudioProvider.bundle"
if ! nm -gU "$PLUGIN/Contents/MacOS/CDAudioProvider" 2>/dev/null | grep -q ' _cdplayer_source_provider_v1$'; then
    echo "Release app is missing the CD playback plug-in or its entry point." >&2
    exit 1
fi
if ! codesign --display --entitlements - --xml "$APP" 2>/dev/null | grep -q 'com.apple.security.cs.disable-library-validation'; then
    echo "Release app cannot load its ad-hoc signed plug-in without disable-library-validation." >&2
    exit 1
fi

codesign --verify --deep --strict --verbose=2 "$APP"
SIGNATURE=$(codesign --display --verbose=4 "$APP" 2>&1)
if ! grep -Eq 'flags=.*runtime' <<<"$SIGNATURE"; then
    echo "Release app is missing the hardened runtime flag." >&2
    exit 1
fi
if [[ "$SIGNING_IDENTITY" == "-" ]]; then
    if ! grep -q 'Signature=adhoc' <<<"$SIGNATURE"; then
        echo "Release app is not ad-hoc signed." >&2
        exit 1
    fi
elif ! grep -Eq '^TeamIdentifier=[A-Za-z0-9]+$' <<<"$SIGNATURE"; then
    echo "The selected signing identity produced an app with no Team ID." >&2
    exit 1
fi

mkdir -p "$PACKAGE_DIR"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
shasum -a 256 "$ZIP"
echo "Release package: $ZIP"
