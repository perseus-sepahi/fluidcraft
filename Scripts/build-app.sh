#!/bin/bash
# Build FluidCraft.app (release) from the SwiftPM products.
#
#   Scripts/build-app.sh            -> dist/FluidCraft.app (ad-hoc signed, this Mac only)
#   Scripts/build-app.sh install    -> also copies it to /Applications
#   Scripts/build-app.sh release    -> Developer ID signed, hardened runtime, notarized and stapled;
#                                      macOS/Direct/FluidCraft.dmg and macOS/Direct/appcast.xml (needs
#                                      the "notary" keychain profile, OpenFOAM for the ready-made GPU
#                                      solver, and Sparkle's signing key: see Scripts/make-appcast.sh)
#
# The GPU pressure solver is built ready-made for every OpenFOAM found on this Mac, and a release
# must have a copy for each version in FLUIDCRAFT_READY_MADE (default below). An OpenFOAM .app kept
# outside /Applications is found when FLUIDCRAFT_OPENFOAM is its path.
#
# Settings a test of updates overrides: FLUIDCRAFT_VERSION, FLUIDCRAFT_BUILD, FLUIDCRAFT_BUNDLE_ID,
# FLUIDCRAFT_FEED_URL, FLUIDCRAFT_SPARKLE_PUBLIC_KEY, FLUIDCRAFT_APP (where to build the app) and
# FLUIDCRAFT_SIGN_ID (sign a non-release build with this identity instead of ad hoc).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="${FLUIDCRAFT_APP:-$ROOT/dist/FluidCraft.app}"
MODE="${1:-}"
cd "$ROOT"

VERSION="${FLUIDCRAFT_VERSION:-1.4.1}"
BUILD="${FLUIDCRAFT_BUILD:-$(git -C "$ROOT" rev-list --count HEAD 2>/dev/null || echo 1)}"
BUNDLE_ID="${FLUIDCRAFT_BUNDLE_ID:-com.williamsepahi.fluidcraft}"
# OpenFOAM versions a release carries the GPU pressure solver ready-made for: the one before and the
# one after OpenFOAM v2612 changed the interface of its linear solvers
READY_MADE="${FLUIDCRAFT_READY_MADE:-v2606 v2612}"
SIGN_ID="Developer ID Application: MOHAMMADREZA SEPAHI (ZY74XX7D42)"
# Updates: the feed lists the latest release (its appcast.xml asset); the public key checks updates.
FEED_URL="${FLUIDCRAFT_FEED_URL:-https://github.com/perseus-sepahi/fluidcraft/releases/latest/download/appcast.xml}"
KEY_FILE="$ROOT/macOS/Direct/sparkle-public-key.txt"
ED_KEY="${FLUIDCRAFT_SPARKLE_PUBLIC_KEY:-$( [ -f "$KEY_FILE" ] && tr -d '[:space:]' < "$KEY_FILE" || true )}"
if [ "$MODE" = "release" ] && [ -z "$ED_KEY" ]; then
    echo "error: a release needs Sparkle's public key in $KEY_FILE (see Scripts/make-appcast.sh)" >&2
    exit 1
fi

# SwiftUI's macros (@State is one on the macOS 27 SDK) ship with Xcode, not with the Command Line
# Tools, so build with Xcode's toolchain when the Command Line Tools are the active developer directory.
if [ -z "${DEVELOPER_DIR:-}" ] && [ "$(xcode-select -p 2>/dev/null)" = /Library/Developer/CommandLineTools ] \
   && [ -d /Applications/Xcode.app/Contents/Developer ]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
    echo "==> Using Xcode's toolchain ($DEVELOPER_DIR)"
fi

echo "==> Building release products"
swift build -c release --product FluidCraft
swift build -c release --product fluidcraft-cli
BIN="$(swift build -c release --show-bin-path)"

if [ ! -f "$ROOT/Assets/AppIcon.icns" ]; then
    echo "==> Generating icon"
    "$ROOT/Scripts/make-icon.sh"
fi

echo "==> Assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/Licenses" "$APP/Contents/Helpers" "$APP/Contents/Frameworks"
cp "$BIN/FluidCraft" "$APP/Contents/MacOS/FluidCraft"
cp "$BIN/fluidcraft-cli" "$APP/Contents/Helpers/fluidcraft"
cp "$ROOT/Assets/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
cp "$ROOT/Assets/Credits.rtf" "$APP/Contents/Resources/Credits.rtf"   # shown in the About box
ditto "$ROOT/Docs/Guide" "$APP/Contents/Resources/Guide"
# the GPU pressure solver's source, compiled on the user's Mac for OpenFOAM versions without a ready-made copy
mkdir -p "$APP/Contents/Resources/metalSolvers/Make" "$APP/Contents/Resources/metalSolvers/bridge"
cp "$ROOT"/OpenFOAM/metalSolvers/{build.sh,metalAMGPCG.C,metalAMGPCG.H} "$APP/Contents/Resources/metalSolvers/"
cp "$ROOT"/OpenFOAM/metalSolvers/Make/{files,options} "$APP/Contents/Resources/metalSolvers/Make/"
cp "$ROOT"/OpenFOAM/metalSolvers/bridge/FCMetal.{h,mm} "$APP/Contents/Resources/metalSolvers/bridge/"

echo "==> Embedding Sparkle (update checks)"
ditto "$BIN/Sparkle.framework" "$APP/Contents/Frameworks/Sparkle.framework"
# Sparkle's XPC services are for sandboxed apps; FluidCraft is not sandboxed
rm -rf "$APP/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices" "$APP/Contents/Frameworks/Sparkle.framework/XPCServices"
install_name_tool -add_rpath @executable_path/../Frameworks "$APP/Contents/MacOS/FluidCraft"
cp "$ROOT/.build/artifacts/sparkle/Sparkle/LICENSE" "$APP/Contents/Resources/Licenses/Sparkle.txt"

echo "==> GPU pressure solver, ready-made for the OpenFOAM versions on this Mac"
"$BIN/fluidcraft-cli" foam gpu-plugin --output "$APP/Contents/Frameworks" \
    || echo "    (no OpenFOAM here: FluidCraft builds the GPU solver on users' Macs instead)"
for v in $READY_MADE; do
    if compgen -G "$APP/Contents/Frameworks/libmetalSolvers-$v-*.dylib" >/dev/null; then
        continue
    elif [ "$MODE" = "release" ]; then
        echo "error: a release includes the GPU solver ready-made for OpenFOAM $v, which has to be on this Mac" >&2
        echo "       (in /Applications, or FLUIDCRAFT_OPENFOAM=<its .app>; FLUIDCRAFT_READY_MADE lists the versions)" >&2
        exit 1
    else
        echo "    (no OpenFOAM $v here: FluidCraft builds the GPU solver for it on users' Macs instead)"
    fi
done

UPDATE_KEYS=""
if [ -n "$ED_KEY" ]; then
    UPDATE_KEYS="    <key>SUFeedURL</key><string>$FEED_URL</string>
    <key>SUPublicEDKey</key><string>$ED_KEY</string>"
    case "$FEED_URL" in http://*)   # a test feed on this Mac
        UPDATE_KEYS="$UPDATE_KEYS
    <key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>" ;;
    esac
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>FluidCraft</string>
    <key>CFBundleDisplayName</key><string>FluidCraft</string>
    <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
    <key>CFBundleVersion</key><string>$BUILD</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleExecutable</key><string>FluidCraft</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>LSMinimumSystemVersion</key><string>15.0</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSHumanReadableCopyright</key><string>© 2026 Perseus Sepahi. Free software under the GNU GPL, version 3.</string>
$UPDATE_KEYS
    <key>UTExportedTypeDeclarations</key>
    <array>
        <dict>
            <key>UTTypeIdentifier</key><string>com.williamsepahi.fluidcraft.case</string>
            <key>UTTypeDescription</key><string>FluidCraft Case</string>
            <key>UTTypeConformsTo</key><array><string>com.apple.package</string></array>
            <key>UTTypeTagSpecification</key><dict><key>public.filename-extension</key><array><string>fluidcraft</string><string>curlew</string></array></dict>
        </dict>
    </array>
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeName</key><string>FluidCraft Case</string>
            <key>LSItemContentTypes</key><array><string>com.williamsepahi.fluidcraft.case</string></array>
            <key>CFBundleTypeRole</key><string>Editor</string>
            <key>LSHandlerRank</key><string>Owner</string>
            <key>LSTypeIsPackage</key><true/>
        </dict>
        <dict>
            <key>CFBundleTypeName</key><string>Mesh File</string>
            <key>CFBundleTypeExtensions</key><array><string>msh</string><string>cas</string></array>
            <key>CFBundleTypeRole</key><string>Viewer</string>
            <key>LSHandlerRank</key><string>Alternate</string>
        </dict>
    </array>
</dict>
</plist>
PLIST
plutil -lint "$APP/Contents/Info.plist" >/dev/null

# Nested code first (Sparkle's helpers, then the framework, the GPU solver, the command-line tool),
# the app last. Release: Developer ID, hardened runtime, secure timestamp (notarization needs all three).
sign_all() {
    local fw="$APP/Contents/Frameworks/Sparkle.framework"
    "$@" "$fw/Versions/B/Autoupdate"
    "$@" "$fw/Versions/B/Updater.app"
    "$@" "$fw"
    for lib in "$APP"/Contents/Frameworks/libmetalSolvers-*.dylib; do
        [ -e "$lib" ] && "$@" "$lib"
    done
    "$@" "$APP/Contents/Helpers/fluidcraft"
    "$@" "$APP"
}

if [ "$MODE" = "release" ]; then
    echo "==> Signing with $SIGN_ID (hardened runtime)"
    sign_all codesign --force --options runtime --timestamp --sign "$SIGN_ID"
    codesign --verify --strict --deep --verbose=1 "$APP"

    OUT="$ROOT/macOS/Direct"
    WORK="$(mktemp -d)"
    trap 'rm -rf "$WORK"' EXIT
    mkdir -p "$OUT"

    echo "==> Notarizing the app"
    ditto -c -k --keepParent "$APP" "$WORK/FluidCraft.zip"
    xcrun notarytool submit "$WORK/FluidCraft.zip" --keychain-profile notary --wait
    xcrun stapler staple "$APP"

    echo "==> Building the disk image"
    mkdir "$WORK/dmg"
    ditto "$APP" "$WORK/dmg/FluidCraft.app"
    ln -s /Applications "$WORK/dmg/Applications"
    rm -f "$OUT/FluidCraft.dmg"
    hdiutil create -volname "FluidCraft" -srcfolder "$WORK/dmg" -ov -format UDZO "$OUT/FluidCraft.dmg" >/dev/null
    codesign --force --timestamp --sign "$SIGN_ID" "$OUT/FluidCraft.dmg"

    echo "==> Notarizing the disk image"
    xcrun notarytool submit "$OUT/FluidCraft.dmg" --keychain-profile notary --wait
    xcrun stapler staple "$OUT/FluidCraft.dmg"
    spctl --assess --type open --context context:primary-signature --verbose "$OUT/FluidCraft.dmg"
    spctl --assess --type execute --verbose "$APP"

    echo "==> Update feed"
    "$ROOT/Scripts/make-appcast.sh" "$OUT/FluidCraft.dmg" "$VERSION" "$BUILD"
    echo "==> Release: $OUT/FluidCraft.dmg ($(du -h "$OUT/FluidCraft.dmg" | cut -f1)) and $OUT/appcast.xml"
    exit 0
fi

if [ -n "${FLUIDCRAFT_SIGN_ID:-}" ]; then
    echo "==> Signing with $FLUIDCRAFT_SIGN_ID (hardened runtime, not notarized)"
    sign_all codesign --force --options runtime --timestamp=none --sign "$FLUIDCRAFT_SIGN_ID"
else
    echo "==> Signing (ad-hoc)"
    sign_all codesign --force --sign -
fi
codesign --verify --strict --deep --verbose=1 "$APP"

if [ "$MODE" = "install" ]; then
    echo "==> Installing to /Applications"
    rm -rf /Applications/FluidCraft.app
    ditto "$APP" /Applications/FluidCraft.app
    touch /Applications/FluidCraft.app
fi
echo "==> Done: $APP"
