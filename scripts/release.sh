#!/usr/bin/env bash
set -euo pipefail

# Build, consistently code-sign, package, and optionally publish a Zerial release.
# Usage:
#   ./scripts/release.sh <version> [--publish]
# Example:
#   ./scripts/release.sh 1.0.1 --publish

VERSION="${1:-}"
PUBLISH="${2:-}"
SIGN_IDENTITY="${ZERIAL_SIGN_IDENTITY:-Zerial Developer}"

if [[ -z "$VERSION" ]]; then
  echo "Usage: $0 <version> [--publish]" >&2
  exit 1
fi

VERSION="${VERSION#v}"
TAG="v${VERSION}"
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

# Verify persistent signing certificate exists in keychain
if ! security find-identity -p codesigning | grep -q "\"${SIGN_IDENTITY}\""; then
  echo "Error: Code signing identity \"${SIGN_IDENTITY}\" not found in keychain." >&2
  echo "Create or import \"${SIGN_IDENTITY}\" so all updates share the same certificate." >&2
  exit 1
fi

echo "==> Building Zerial ${TAG} (Release)..."
xcodebuild \
  -project Zerial.xcodeproj \
  -scheme Zerial \
  -configuration Release \
  -derivedDataPath build/DerivedData \
  -skipPackagePluginValidation \
  MARKETING_VERSION="${VERSION}" \
  build

APP_PATH="build/DerivedData/Build/Products/Release/Zerial.app"
ZIP_PATH="build/Zerial-${TAG}-macOS.zip"

echo "==> Signing ${APP_PATH} with \"${SIGN_IDENTITY}\"..."
codesign --force --deep \
  --sign "${SIGN_IDENTITY}" \
  --entitlements SerialTerm/SerialTerm.entitlements \
  --timestamp=none \
  "${APP_PATH}"

echo "==> Verifying signature..."
codesign --verify --deep --strict --verbose=2 "${APP_PATH}"
codesign -dvv "${APP_PATH}" 2>&1 | grep -E "^(Identifier|Authority|CDHash)="

echo "==> Packaging ${ZIP_PATH}..."
rm -f "${ZIP_PATH}"
ditto -c -k --sequesterRsrc --keepParent "${APP_PATH}" "${ZIP_PATH}"
ls -lh "${ZIP_PATH}"

if [[ "$PUBLISH" == "--publish" ]]; then
  echo "==> Publishing GitHub Release ${TAG}..."
  gh release create "${TAG}" "${ZIP_PATH}" \
    --title "Zerial ${TAG}" \
    --generate-notes
  echo "==> Release ${TAG} published!"
else
  echo "==> Done. Archive ready at ${ZIP_PATH}"
  echo "    Run with --publish to create the GitHub Release."
fi
