# Safari MCP — convenience targets. Recipes use tabs (Make requirement).
.PHONY: test driver-test bridge-test epipe-test lifetime-test auto-test toggle-test mode-test safari-test build-driver build-extension release install install-release install-auto install-server uninstall uninstall-server icons clean

# Where the driver binary is permanently installed, decoupled from this checkout so the
# dev directory stays disposable. Override with PREFIX=... or DESTBIN=...
PREFIX ?= /usr/local
DESTBIN ?= $(PREFIX)/bin/safari-mcp
# Stable signing identity so TCC remembers the Automation grant across rebuilds. If it isn't in
# your keychain the build signs ad-hoc (and macOS re-prompts after every rebuild); set your own.
SIGN_IDENTITY ?= Developer ID Application: Closiq Inc. (QFJW3NFT2M)
# The tests start plain `safari-mcp`; keep them in-process whatever the machine's mode file says.
TESTENV = SAFARI_MCP_MODE=local

test: driver-test bridge-test epipe-test lifetime-test auto-test toggle-test mode-test

# Copy $(SRC) to $(DESTBIN) as a new file renamed over the old one: overwriting a running
# Mach-O in place can get the processes still executing it killed for an invalid code
# signature, while a rename leaves them on the old inode until they exit. Then register
# plain `$(DESTBIN)` as a global (user-scope) MCP server; the mode lives in the mode file.
# Uses sudo only if $(DESTBIN)'s dir isn't writable.
define install_bin
	@echo "==> Installing $(1) -> $(DESTBIN)"; \
	if [ -w "$(dir $(DESTBIN))" ]; then cp -f "$(1)" "$(DESTBIN).new" && chmod 755 "$(DESTBIN).new" && mv -f "$(DESTBIN).new" "$(DESTBIN)"; \
	else echo "    ($(dir $(DESTBIN)) needs sudo)"; sudo install -m 755 "$(1)" "$(DESTBIN).new" && sudo mv -f "$(DESTBIN).new" "$(DESTBIN)"; fi; \
	codesign --verify --strict --verbose=1 "$(DESTBIN)" && echo "    signature OK"; \
	if claude mcp get safari 2>/dev/null | grep -q "Command: $(DESTBIN)$$"; then echo "    'safari' already registered as $(DESTBIN)"; \
	else claude mcp remove safari --scope user >/dev/null 2>&1 || true; claude mcp add safari --scope user -- "$(DESTBIN)"; fi; \
	"$(DESTBIN)" mode
endef

# Build+sign the driver for this Mac and install it.
install:
	@SRC="$$(SMCP_SIGN_IDENTITY="$(SIGN_IDENTITY)" ./scripts/build-driver.sh release | tail -1)" && \
	$(MAKE) --no-print-directory _install SRC="$$SRC"
	@echo ""
	@echo "Next:"
	@echo "  1. make build-extension   # then build/run it once in Xcode (see README)"
	@echo "  2. Restart your MCP client (e.g. Claude Code) to load the safari_* tools."
	@echo "  Shared server for all sessions: $(DESTBIN) mode auto   (undo: mode local)"

# Install the notarized release binary built by `make release`.
install-release:
	@test -x dist/safari-mcp || { echo "dist/safari-mcp missing: run make release first"; exit 1; }
	@$(MAKE) --no-print-directory _install SRC="$(CURDIR)/dist/safari-mcp"

_install:
	$(call install_bin,$(SRC))

# Universal, Developer ID signed, notarized: dist/safari-mcp and dist/safari-mcp-v<ver>-macos.zip.
release:
	./scripts/release.sh

# Auto mode is a switch, not an install option: `safari-mcp mode auto|local` flips it at any
# time. These targets are kept as shortcuts.
install-auto: install
	"$(DESTBIN)" mode auto

install-server:
	"$(DESTBIN)" mode auto

uninstall-server:
	"$(DESTBIN)" mode local

uninstall:
	@if [ -x "$(DESTBIN)" ]; then "$(DESTBIN)" mode local; fi
	@claude mcp remove safari --scope user >/dev/null 2>&1 || true
	@if [ -w "$(dir $(DESTBIN))" ]; then rm -f "$(DESTBIN)"; else sudo rm -f "$(DESTBIN)"; fi
	@echo "✓ Removed $(DESTBIN) and unregistered 'safari'."

driver-test:
	cd driver && swift build && $(TESTENV) python3 test/protocol_selftest.py

bridge-test:
	cd driver && swift build && $(TESTENV) node test/bridge_selftest.mjs

epipe-test:
	cd driver && swift build && $(TESTENV) python3 test/epipe_selftest.py

lifetime-test:
	cd driver && swift build && $(TESTENV) python3 test/lifetime_selftest.py

auto-test:
	cd driver && swift build && $(TESTENV) node test/auto_selftest.mjs

# Loads a LaunchAgent under a test-only label (always booted out) to flip the toggle both ways.
toggle-test:
	cd driver && swift build && node test/toggle_selftest.mjs

# The popup's auto/local switch over the bridge (getMode/setMode). Part of it loads a LaunchAgent
# under a test-only label (always booted out).
mode-test:
	cd driver && swift build && node test/mode_selftest.mjs

# Needs real Safari (Automation grant, "Allow JavaScript from Apple Events", Screen Recording).
# Works only in windows it opens itself. Not part of `make test`.
safari-test:
	cd driver && swift build && $(TESTENV) python3 test/memory_soak.py && python3 test/memory_soak.py --auto \
	    && python3 test/auto_integration.py

build-driver:
	SMCP_SIGN_IDENTITY="$(SIGN_IDENTITY)" ./scripts/build-driver.sh release

build-extension:
	./scripts/build-extension.sh

icons:
	python3 scripts/make-icons.py

clean:
	cd driver && swift package clean
	rm -rf app dist
