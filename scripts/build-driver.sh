#!/usr/bin/env bash
# Build and code-sign the native safari-mcp driver.
#
#   scripts/build-driver.sh [debug|release] [--universal]
#
# Prints the signed binary's path as the last line of stdout.
#
# Signing matters here: macOS TCC ties the Automation/Apple-Events grant to the binary's
# code signature. Set SMCP_SIGN_IDENTITY to a STABLE identity (e.g. an Apple Development or
# Developer ID cert) so you approve the Safari prompt ONCE; the ad-hoc default ("-") gets a
# fresh identity each rebuild and re-prompts. An identity that isn't in the keychain falls back
# to ad-hoc with a warning.
set -euo pipefail

HERE="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG="${1:-release}"
ARCH_ARGS=()
[[ "${2:-}" == "--universal" ]] && ARCH_ARGS=(--arch arm64 --arch x86_64)
IDENTITY="${SMCP_SIGN_IDENTITY:--}"

if [[ "$IDENTITY" != "-" ]] && ! security find-identity -v -p codesigning | grep -qF "\"$IDENTITY\""; then
    echo "warning: signing identity '$IDENTITY' not found in the keychain; signing ad-hoc" >&2
    IDENTITY="-"
fi

cd "$HERE/driver"

echo "==> Building safari-mcp ($CONFIG${ARCH_ARGS:+, universal})…" >&2
swift build -c "$CONFIG" ${ARCH_ARGS[@]+"${ARCH_ARGS[@]}"} >&2
BIN="$(swift build -c "$CONFIG" ${ARCH_ARGS[@]+"${ARCH_ARGS[@]}"} --show-bin-path)/safari-mcp"

# A secure timestamp is required for notarization; skip it for ad-hoc and dev identities so a
# build works offline.
TS=()
[[ "$IDENTITY" == "Developer ID Application:"* ]] && TS=(--timestamp)

echo "==> Signing with '$IDENTITY' (hardened runtime + apple-events entitlement)…" >&2
codesign --force --options runtime ${TS[@]+"${TS[@]}"} \
    --identifier safari-mcp \
    --sign "$IDENTITY" \
    --entitlements "$HERE/driver/safari-mcp.entitlements" \
    "$BIN" >&2
codesign --verify --strict "$BIN" >&2
codesign --display --verbose=2 "$BIN" 2>&1 | grep -E '^(Identifier|Authority|TeamIdentifier|Format)=' >&2 || true

echo "$BIN"
