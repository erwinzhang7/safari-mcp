#!/usr/bin/env bash
# Build the release driver: universal, Developer ID signed, notarized.
#
#   scripts/release.sh      → dist/safari-mcp and dist/safari-mcp-v<version>-macos.zip
#
# Needs a "Developer ID Application" identity in the keychain (SMCP_RELEASE_IDENTITY) and an
# App Store Connect API key for notarytool. The key is read from an env file
# (SMCP_ASC_ENV, default ~/.config/appstore/env) defining ASC_KEY_ID, ASC_ISSUER_ID and
# ASC_KEY_PATH; nothing from it is printed.
#
# A bare Mach-O can't carry a stapled ticket (stapler works on bundles, disk images and
# packages), so Gatekeeper checks the notarization online the first time the binary runs from a
# quarantined download. `spctl -t install` below does that same online check.
set -euo pipefail

HERE="$(cd "$(dirname "$0")/.." && pwd)"
IDENTITY="${SMCP_RELEASE_IDENTITY:-Developer ID Application: Closiq Inc. (QFJW3NFT2M)}"
ASC_ENV="${SMCP_ASC_ENV:-$HOME/.config/appstore/env}"
VERSION="$(sed -n 's/^let safariMCPVersion = "\(.*\)"/\1/p' "$HERE/driver/Sources/safari-mcp/Runtime/Runtime.swift")"
[[ -n "$VERSION" ]] || { echo "cannot read safariMCPVersion" >&2; exit 1; }
DIST="$HERE/dist"
ZIP="$DIST/safari-mcp-v$VERSION-macos.zip"

security find-identity -v -p codesigning | grep -qF "\"$IDENTITY\"" \
    || { echo "signing identity '$IDENTITY' not in the keychain" >&2; exit 1; }
[[ -r "$ASC_ENV" ]] || { echo "notarization key env $ASC_ENV not readable" >&2; exit 1; }
# shellcheck disable=SC1090
set -a; source "$ASC_ENV"; set +a
: "${ASC_KEY_ID:?missing in $ASC_ENV}" "${ASC_ISSUER_ID:?missing in $ASC_ENV}" "${ASC_KEY_PATH:?missing in $ASC_ENV}"
ASC_KEY_PATH="${ASC_KEY_PATH/#\~/$HOME}"

BIN="$(SMCP_SIGN_IDENTITY="$IDENTITY" "$HERE/scripts/build-driver.sh" release --universal | tail -1)"

rm -rf "$DIST"
mkdir -p "$DIST/stage/safari-mcp-v$VERSION"
cp "$BIN" "$DIST/safari-mcp"
STAGE="$DIST/stage/safari-mcp-v$VERSION"
cp "$BIN" "$STAGE/safari-mcp"
cp "$HERE/LICENSE" "$STAGE/LICENSE"
cat > "$STAGE/README.txt" <<EOF
safari-mcp $VERSION for macOS 13 or later (universal: Apple silicon and Intel).
Developer ID signed by Closiq Inc. (QFJW3NFT2M) and notarized by Apple.

Install:
  mkdir -p ~/bin && cp safari-mcp ~/bin/ && chmod 755 ~/bin/safari-mcp
  claude mcp add safari --scope user -- ~/bin/safari-mcp

Switch between in-process and the shared server at any time:
  safari-mcp mode            # show the current mode
  safari-mcp mode auto       # one shared server for all sessions (LaunchAgent)
  safari-mcp mode local      # every session runs its own driver (default)

The Safari extension is built from source; see https://github.com/erwinzhang7/safari-mcp
EOF
( cd "$DIST/stage" && ditto -c -k --keepParent "safari-mcp-v$VERSION" "$ZIP" )
rm -rf "$DIST/stage"

echo "==> Notarizing $(basename "$ZIP") (waits for Apple)…"
xcrun notarytool submit "$ZIP" --key "$ASC_KEY_PATH" --key-id "$ASC_KEY_ID" --issuer "$ASC_ISSUER_ID" \
    --wait --timeout 30m --output-format json | tee "$DIST/notarization.json"
STATUS="$(/usr/bin/plutil -extract status raw -o - "$DIST/notarization.json" 2>/dev/null || true)"
if [[ "$STATUS" != "Accepted" ]]; then
    SUB="$(/usr/bin/plutil -extract id raw -o - "$DIST/notarization.json" 2>/dev/null || true)"
    echo "notarization status: ${STATUS:-unknown}" >&2
    [[ -n "$SUB" ]] && xcrun notarytool log "$SUB" --key "$ASC_KEY_PATH" --key-id "$ASC_KEY_ID" \
        --issuer "$ASC_ISSUER_ID" >&2 || true
    exit 1
fi

echo "==> Verifying"
codesign --verify --strict --verbose=2 "$DIST/safari-mcp"
codesign --display --verbose=2 "$DIST/safari-mcp" 2>&1 | grep -E '^(Identifier|Format|Authority|TeamIdentifier|Timestamp|Runtime)'
# Gatekeeper's notarization lookup can lag the Accepted status by a few seconds.
for i in 1 2 3 4 5 6; do
    if OUT="$(spctl -a -vvv -t install "$DIST/safari-mcp" 2>&1)"; then break; fi
    sleep 10
done
echo "$OUT"
grep -q "source=Notarized Developer ID" <<<"$OUT" || { echo "spctl did not report a notarized Developer ID" >&2; exit 1; }
( cd "$DIST" && shasum -a 256 "$(basename "$ZIP")" | tee "$(basename "$ZIP").sha256" )
echo "==> $ZIP"
