#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

if [[ "$(uname -s)" != Darwin ]]; then
    echo "TokSpeed release packaging requires macOS and Xcode Command Line Tools." >&2
    exit 1
fi

usage() {
    cat <<'EOF'
Usage: scripts/package-release.sh [options]

Build and package TokSpeed into distributable .dmg, .zip, and SHA256SUMS.txt
artifacts using only standard macOS system tools.

Options:
  --version <semver>      Release version (strips leading 'v'; defaults to Resources/Info.plist)
  --build-number <n>      CFBundleVersion override (optional; defaults to Resources/Info.plist)
  --output-dir <dir>      Output directory for release artifacts (default: dist)
  --universal <0|1>       Build Universal Binary (arm64 + x86_64) when 1 (default: 1)
  --update-cask           Write version and .dmg SHA256 into Casks/tokspeed.rb (requires --universal 1)
  -h, --help              Show this help message

Optional environment variables:
  BUILD_DIR                     Build staging directory (default: ./build)
  SIGN_IDENTITY                 codesign identity (default: '-', ad-hoc)
  CODESIGN_KEYCHAIN             Keychain path for developer signing certificate
  APPLE_NOTARY_KEYCHAIN_PROFILE Keychain profile name for xcrun notarytool
  APPLE_NOTARY_APPLE_ID         Apple ID for notarization (with TEAM_ID + PASSWORD)
  APPLE_NOTARY_TEAM_ID          Apple Developer Team ID for notarization
  APPLE_NOTARY_PASSWORD         App-specific password for notarization
EOF
}

VERSION=""
BUILD_NUMBER="${TOKSPEED_BUILD_NUMBER:-}"
OUTPUT_DIR="dist"
UNIVERSAL_FLAG="${UNIVERSAL:-1}"
UPDATE_CASK=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --version)
            [[ $# -ge 2 ]] || { echo "Error: --version requires a value." >&2; exit 2; }
            VERSION="$2"
            shift 2
            ;;
        --version=*)
            VERSION="${1#*=}"
            shift
            ;;
        --build-number)
            [[ $# -ge 2 ]] || { echo "Error: --build-number requires a value." >&2; exit 2; }
            BUILD_NUMBER="$2"
            shift 2
            ;;
        --build-number=*)
            BUILD_NUMBER="${1#*=}"
            shift
            ;;
        --output-dir)
            [[ $# -ge 2 ]] || { echo "Error: --output-dir requires a value." >&2; exit 2; }
            OUTPUT_DIR="$2"
            shift 2
            ;;
        --output-dir=*)
            OUTPUT_DIR="${1#*=}"
            shift
            ;;
        --universal)
            [[ $# -ge 2 ]] || { echo "Error: --universal requires 0 or 1." >&2; exit 2; }
            UNIVERSAL_FLAG="$2"
            shift 2
            ;;
        --universal=*)
            UNIVERSAL_FLAG="${1#*=}"
            shift
            ;;
        --update-cask)
            UPDATE_CASK=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Error: unknown argument '$1'. Use --help for usage." >&2
            exit 2
            ;;
    esac
done

if [[ -z "$VERSION" ]]; then
    VERSION="$(plutil -extract CFBundleShortVersionString raw -o - Resources/Info.plist)"
fi
# Strip optional leading v/V prefix (e.g. v0.2.0 -> 0.2.0).
VERSION="${VERSION#[vV]}"

SEMVER_REGEX='^[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$'
if [[ ! "$VERSION" =~ $SEMVER_REGEX ]]; then
    echo "Error: invalid version '$VERSION' (expected SemVer such as 0.2.0)." >&2
    exit 2
fi

if [[ "$UNIVERSAL_FLAG" != "0" && "$UNIVERSAL_FLAG" != "1" ]]; then
    echo "Error: --universal must be 0 or 1 (got '$UNIVERSAL_FLAG')." >&2
    exit 2
fi

if [[ "$UPDATE_CASK" == "1" && "$UNIVERSAL_FLAG" != "1" ]]; then
    echo "Error: --update-cask requires --universal 1 because Casks/tokspeed.rb targets the universal .dmg." >&2
    exit 2
fi

mkdir -p "$OUTPUT_DIR"
OUT_DIR="$(cd "$OUTPUT_DIR" && pwd)"

BUILD_DIR="${BUILD_DIR:-$ROOT/build}"
mkdir -p "$BUILD_DIR"
BUILD_DIR="$(cd "$BUILD_DIR" && pwd)"
APP="$BUILD_DIR/TokSpeed.app"

SIGN_IDENTITY="${SIGN_IDENTITY:--}"
CODESIGN_KEYCHAIN_ARGS=()
if [[ -n "${CODESIGN_KEYCHAIN:-}" ]]; then
    CODESIGN_KEYCHAIN_ARGS=(--keychain "$CODESIGN_KEYCHAIN")
fi

STAGE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/tokspeed-release.XXXXXX")"
cleanup() {
    if [[ -n "${STAGE_DIR:-}" && -d "$STAGE_DIR" ]]; then
        rm -rf "$STAGE_DIR"
    fi
}
trap cleanup EXIT

echo "==> Building TokSpeed v$VERSION (universal=$UNIVERSAL_FLAG, sign=$SIGN_IDENTITY)"
UNIVERSAL="$UNIVERSAL_FLAG" \
TOKSPEED_VERSION="$VERSION" \
TOKSPEED_BUILD_NUMBER="$BUILD_NUMBER" \
SIGN_IDENTITY="$SIGN_IDENTITY" \
CODESIGN_KEYCHAIN="${CODESIGN_KEYCHAIN:-}" \
BUILD_DIR="$BUILD_DIR" \
    bash "$ROOT/scripts/build.sh"

BUNDLED_VERSION="$(plutil -extract CFBundleShortVersionString raw -o - "$APP/Contents/Info.plist")"
if [[ "$BUNDLED_VERSION" != "$VERSION" ]]; then
    echo "Error: expected bundled CFBundleShortVersionString '$VERSION', got '$BUNDLED_VERSION'." >&2
    exit 1
fi

if [[ "$UNIVERSAL_FLAG" == "1" ]]; then
    ARCH_LABEL="universal"
    for binary in "$APP/Contents/MacOS/TokSpeed" "$APP/Contents/Helpers/tokspeed-cursor-hook"; do
        archs="$(lipo -archs "$binary")"
        echo "Verified architectures ($binary): $archs"
        if [[ " $archs " != *" arm64 "* || " $archs " != *" x86_64 "* ]]; then
            echo "Error: expected arm64 and x86_64 slices in $binary, got: $archs" >&2
            exit 1
        fi
    done
else
    ARCH_LABEL="$(uname -m)"
fi

echo "==> Verifying code signature"
codesign --verify --deep --strict "$APP"

ZIP_NAME="TokSpeed-${VERSION}-${ARCH_LABEL}.zip"
DMG_NAME="TokSpeed-${VERSION}-${ARCH_LABEL}.dmg"
ZIP_PATH="$OUT_DIR/$ZIP_NAME"
DMG_PATH="$OUT_DIR/$DMG_NAME"

# Determine optional Apple notarization configuration.
NOTARY_ARGS=()
CAN_NOTARIZE=0
if [[ "$SIGN_IDENTITY" != "-" ]]; then
    if [[ -n "${APPLE_NOTARY_KEYCHAIN_PROFILE:-}" ]]; then
        NOTARY_ARGS=(--keychain-profile "$APPLE_NOTARY_KEYCHAIN_PROFILE")
        CAN_NOTARIZE=1
    elif [[ -n "${APPLE_NOTARY_APPLE_ID:-}" && -n "${APPLE_NOTARY_TEAM_ID:-}" && -n "${APPLE_NOTARY_PASSWORD:-}" ]]; then
        NOTARY_ARGS=(
            --apple-id "$APPLE_NOTARY_APPLE_ID"
            --team-id "$APPLE_NOTARY_TEAM_ID"
            --password "$APPLE_NOTARY_PASSWORD"
        )
        CAN_NOTARIZE=1
    fi
fi

echo "==> Packaging ZIP: $ZIP_PATH"
rm -f "$ZIP_PATH"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP_PATH"

if [[ "$CAN_NOTARIZE" == "1" ]]; then
    echo "==> Submitting app archive for Apple notarization"
    xcrun notarytool submit "$ZIP_PATH" "${NOTARY_ARGS[@]}" --wait
    xcrun stapler staple "$APP"
    spctl -a -vv --type execute "$APP"
    echo "==> Re-packaging stapled app into ZIP: $ZIP_PATH"
    rm -f "$ZIP_PATH"
    ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP_PATH"
fi

echo "==> Packaging DMG: $DMG_PATH"
DMG_STAGE="$STAGE_DIR/dmg-root"
rm -rf "$DMG_STAGE"
mkdir -p "$DMG_STAGE"
ditto "$APP" "$DMG_STAGE/TokSpeed.app"
ln -s /Applications "$DMG_STAGE/Applications"

rm -f "$DMG_PATH"
attempt=1
until hdiutil create -volname "TokSpeed" -srcfolder "$DMG_STAGE" -ov -format UDZO "$DMG_PATH"; do
    if [[ "$attempt" -ge 3 ]]; then
        echo "Error: hdiutil create failed after $attempt attempts." >&2
        exit 1
    fi
    attempt=$((attempt + 1))
    echo "Retrying hdiutil create (attempt $attempt/3)..." >&2
    sleep 2
done

if [[ "$SIGN_IDENTITY" != "-" ]]; then
    echo "==> Signing DMG with identity: $SIGN_IDENTITY"
    codesign --force --timestamp ${CODESIGN_KEYCHAIN_ARGS[@]+"${CODESIGN_KEYCHAIN_ARGS[@]}"} --sign "$SIGN_IDENTITY" "$DMG_PATH"
    codesign --verify --verbose=2 "$DMG_PATH"
fi

if [[ "$CAN_NOTARIZE" == "1" ]]; then
    echo "==> Submitting DMG for Apple notarization"
    xcrun notarytool submit "$DMG_PATH" "${NOTARY_ARGS[@]}" --wait
    xcrun stapler staple "$DMG_PATH"
    xcrun stapler validate "$DMG_PATH"
elif [[ "$SIGN_IDENTITY" == "-" ]]; then
    echo "==> Skipping notarization (ad-hoc signing with SIGN_IDENTITY='-'; producing unsigned/ad-hoc release artifacts)."
else
    echo "==> Skipping notarization (APPLE_NOTARY_KEYCHAIN_PROFILE or APPLE_NOTARY_APPLE_ID/TEAM_ID/PASSWORD not configured)."
fi

echo "==> Generating SHA256SUMS.txt"
(
    cd "$OUT_DIR"
    shasum -a 256 "$DMG_NAME" "$ZIP_NAME" > SHA256SUMS.txt
    shasum -a 256 -c SHA256SUMS.txt
)

if [[ "$UPDATE_CASK" == "1" ]]; then
    CASK_FILE="$ROOT/Casks/tokspeed.rb"
    if [[ ! -f "$CASK_FILE" ]]; then
        echo "Error: $CASK_FILE not found." >&2
        exit 1
    fi
    DMG_SHA256="$(shasum -a 256 "$DMG_PATH" | awk '{print $1}')"
    ruby -e '
      path, version, sha = ARGV
      content = File.read(path)
      version_re = /^(\s*version\s+)"[^"]*"/
      sha_re = /^(\s*sha256\s+)(?::no_check|"[0-9a-fA-F]{64}")/
      raise "Could not locate version line in #{path}" unless content.match?(version_re)
      raise "Could not locate sha256 line in #{path}" unless content.match?(sha_re)
      updated = content.sub(version_re, "\\1\"#{version}\"").sub(sha_re, "\\1\"#{sha}\"")
      File.write(path, updated)
    ' "$CASK_FILE" "$VERSION" "$DMG_SHA256"
    ruby -c "$CASK_FILE" >/dev/null
    echo "Updated $CASK_FILE (version=$VERSION, sha256=$DMG_SHA256)"
fi

echo ""
echo "Release artifacts ready in $OUT_DIR:"
ls -lh "$DMG_PATH" "$ZIP_PATH" "$OUT_DIR/SHA256SUMS.txt"
echo ""
cat "$OUT_DIR/SHA256SUMS.txt"
