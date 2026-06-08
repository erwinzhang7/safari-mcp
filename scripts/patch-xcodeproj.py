#!/usr/bin/env python3
"""Post-process the converter's Xcode project so the extension can reach the native driver.

Idempotent — safe to re-run after regenerating the project with safari-web-extension-converter.

Applies two changes to the SafariMCP Extension target:
  1) ENABLE_OUTGOING_NETWORK_CONNECTIONS = YES  (build setting → com.apple.security.network.client)
     so the sandboxed extension may open the WebSocket to ws://127.0.0.1 (the driver bridge).
  2) NSAppTransportSecurity.NSAllowsLocalNetworking = true in the extension Info.plist
     so ATS permits the insecure ws:// connection to localhost.
"""
import os
import plistlib
import re
import sys

ROOT = os.path.join(os.path.dirname(__file__), "..", "app", "SafariMCP")
PBXPROJ = os.path.join(ROOT, "SafariMCP.xcodeproj", "project.pbxproj")
EXT_INFO = os.path.join(ROOT, "SafariMCP Extension", "Info.plist")
EXT_INFOPLIST_MARKER = 'INFOPLIST_FILE = "SafariMCP Extension/Info.plist";'


def patch_pbxproj():
    with open(PBXPROJ, "r") as f:
        s = f.read()
    # Guard on the EXTENSION specifically: the converter already sets this on the app
    # target, so a global presence check would wrongly skip. Check for the setting sitting
    # immediately above the extension's unique INFOPLIST_FILE line.
    already = re.compile(
        r"ENABLE_OUTGOING_NETWORK_CONNECTIONS = YES;\s*\n[ \t]+" + re.escape(EXT_INFOPLIST_MARKER)
    )
    if already.search(s):
        print("pbxproj: outgoing-network setting already on the extension — skipping")
        return
    # Insert the setting on the same indentation, just before the extension target's
    # unique INFOPLIST_FILE line (present once per extension build config).
    pat = re.compile(r'(\n([ \t]+))' + re.escape(EXT_INFOPLIST_MARKER))
    def repl(m):
        indent = m.group(2)
        return f"\n{indent}ENABLE_OUTGOING_NETWORK_CONNECTIONS = YES;" + m.group(0)
    new, n = pat.subn(repl, s)
    if n == 0:
        print("pbxproj: ERROR — extension config marker not found", file=sys.stderr)
        sys.exit(1)
    with open(PBXPROJ, "w") as f:
        f.write(new)
    print(f"pbxproj: added ENABLE_OUTGOING_NETWORK_CONNECTIONS to {n} extension config(s)")


def patch_bundle_ids():
    # The converter emits a casing mismatch: app = com.erwin.SafariMCP but extension =
    # com.erwin.safarimcp.Extension. Xcode requires the embedded extension's id to be
    # prefixed by the app's id (case-sensitive), so normalize the app id to lowercase.
    with open(PBXPROJ, "r") as f:
        s = f.read()
    if "PRODUCT_BUNDLE_IDENTIFIER = com.erwin.SafariMCP;" not in s:
        print("pbxproj: app bundle id already normalized — skipping")
        return
    s = s.replace(
        "PRODUCT_BUNDLE_IDENTIFIER = com.erwin.SafariMCP;",
        "PRODUCT_BUNDLE_IDENTIFIER = com.erwin.safarimcp;",
    )
    with open(PBXPROJ, "w") as f:
        f.write(s)
    print("pbxproj: normalized app bundle id → com.erwin.safarimcp (extension prefix fix)")


def patch_ats():
    with open(EXT_INFO, "rb") as f:
        plist = plistlib.load(f)
    ats = plist.get("NSAppTransportSecurity", {})
    if ats.get("NSAllowsLocalNetworking") is True:
        print("Info.plist: ATS local-networking already enabled — skipping")
        return
    ats["NSAllowsLocalNetworking"] = True
    plist["NSAppTransportSecurity"] = ats
    with open(EXT_INFO, "wb") as f:
        plistlib.dump(plist, f)
    print("Info.plist: enabled NSAppTransportSecurity.NSAllowsLocalNetworking")


if __name__ == "__main__":
    if not os.path.exists(PBXPROJ):
        print(f"No project at {PBXPROJ} — run the converter first.", file=sys.stderr)
        sys.exit(1)
    patch_pbxproj()
    patch_bundle_ids()
    patch_ats()
    print("Done.")
