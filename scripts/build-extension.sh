#!/usr/bin/env bash
# Regenerate the Safari app/extension Xcode project from the extension/ source, then apply
# the required patches. The generated project (app/) is a build artifact — extension/ is the
# source of truth. Re-run this whenever you change anything under extension/.
set -euo pipefail

HERE="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="SafariMCP"
BUNDLE_ID="com.erwin.safarimcp"

echo "==> Converting extension/ → Safari Xcode project…"
xcrun safari-web-extension-converter \
    --macos-only --swift --copy-resources \
    --app-name "$APP_NAME" \
    --bundle-identifier "$BUNDLE_ID" \
    --project-location "$HERE/app" \
    --no-open --no-prompt --force \
    "$HERE/extension"

echo "==> Patching project (network.client entitlement, localhost ATS, bundle-id prefix)…"
python3 "$HERE/scripts/patch-xcodeproj.py"

PROJ="$HERE/app/$APP_NAME/$APP_NAME.xcodeproj"
echo
echo "==> Done.  Project: $PROJ"
echo
echo "   To build & run (your steps — these need the Xcode GUI / Safari):"
echo "     1. open \"$PROJ\""
echo "     2. Select both targets → Signing & Capabilities → set Team/identity"
echo "        (your 'NotchApp Dev' cert, or add a free Apple ID for a Development cert)."
echo "     3. Product ▸ Run (builds the app, installs the extension)."
echo "     4. Safari ▸ Settings ▸ Advanced ▸ 'Show features for web developers'."
echo "     5. Safari ▸ Develop ▸ 'Allow Unsigned Extensions' (if using the self-signed cert)."
echo "     6. Safari ▸ Settings ▸ Extensions ▸ enable 'Safari MCP'."
echo "     7. On a site, click the toolbar icon ▸ 'Always Allow on This Website'."
echo
echo "   Headless compile check (no signing):"
echo "     xcodebuild -project \"$PROJ\" -scheme $APP_NAME -configuration Debug \\"
echo "       -destination 'platform=macOS,arch=arm64' CODE_SIGNING_ALLOWED=NO build"
