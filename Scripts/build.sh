#!/bin/zsh
# Build Bridge.app (Debug by default; pass "release" for Release) and print its path.
set -euo pipefail
cd "$(dirname "$0")/.."
CONFIG=Debug; [[ "${1:-}" == "release" ]] && CONFIG=Release
xcodegen generate --quiet
DERIVED="$PWD/build"
set +e
xcodebuild -project Bridge.xcodeproj -scheme Bridge -configuration "$CONFIG" \
  -derivedDataPath "$DERIVED" -skipPackagePluginValidation -skipMacroValidation -quiet build 2>&1 | grep -E "error:|warning: unre|BUILD"
STATUS=${pipestatus[1]}
set -e
[[ $STATUS -eq 0 ]] || { echo "BUILD FAILED"; exit 1; }
APP="$DERIVED/Build/Products/$CONFIG/Bridge.app"
echo "BUILT: $APP"
