#!/usr/bin/env bash
# Build and code-sign the native safari-mcp driver.
#
# Signing matters here: macOS TCC ties the Automation/Apple-Events grant to the binary's
# code signature. Set SMCP_SIGN_IDENTITY to a STABLE identity (e.g. an Apple Development or
# Developer ID cert) so you approve the Safari prompt ONCE; the ad-hoc default ("-") gets a
# fresh identity each rebuild and re-prompts.
set -euo pipefail

HERE="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG="${1:-release}"
IDENTITY="${SMCP_SIGN_IDENTITY:--}"

cd "$HERE/driver"

echo "==> Building safari-mcp ($CONFIG)…"
swift build -c "$CONFIG"
BIN="$(swift build -c "$CONFIG" --show-bin-path)/safari-mcp"

echo "==> Signing with '$IDENTITY' (hardened runtime + apple-events entitlement)…"
codesign --force --options runtime \
    --sign "$IDENTITY" \
    --entitlements "$HERE/driver/safari-mcp.entitlements" \
    "$BIN"
codesign --display --verbose=2 "$BIN" 2>&1 | sed -n '1,3p' || true

echo
echo "==> Built: $BIN"
echo "    Register with Claude Code (use --scope user to make it global):"
echo "      claude mcp add safari --scope user -- \"$BIN\""
echo
echo "    First run will trigger a macOS Automation prompt for Safari — approve it."
echo "    Also enable: Safari ▸ Settings ▸ Advanced ▸ 'Show features for web developers',"
echo "    then Develop ▸ 'Allow JavaScript from Apple Events'."
