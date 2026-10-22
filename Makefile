# Safari MCP — convenience targets. Recipes use tabs (Make requirement).
.PHONY: test driver-test bridge-test epipe-test lifetime-test auto-test safari-test build-driver build-extension install install-auto install-server uninstall uninstall-server icons clean

# Where the driver binary is permanently installed, decoupled from this checkout so the
# dev directory stays disposable. Override with PREFIX=... or DESTBIN=...
PREFIX ?= /usr/local
DESTBIN ?= $(PREFIX)/bin/safari-mcp
# Stable signing identity so TCC remembers the Automation grant across rebuilds.
SIGN_IDENTITY ?= NotchApp Dev
# Extra arguments the MCP client starts the driver with ("--auto" for the shared server).
MCP_ARGS ?=
LAUNCHD_LABEL ?= dev.safari-mcp.server
LAUNCHD_PLIST ?= $(HOME)/Library/LaunchAgents/$(LAUNCHD_LABEL).plist

test: driver-test bridge-test epipe-test lifetime-test auto-test

# One command: build+sign the driver, copy it OUT of .build/ to $(DESTBIN), and register
# it. The copy goes to a new file renamed over the old one: overwriting a running Mach-O in
# place can get the processes still executing it killed for an invalid code signature.
# it as a global (user-scope) MCP server. Uses sudo only if $(DESTBIN)'s dir isn't writable.
install:
	SMCP_SIGN_IDENTITY="$(SIGN_IDENTITY)" ./scripts/build-driver.sh release
	@SRC="$$(cd driver && swift build -c release --show-bin-path)/safari-mcp"; \
	echo "==> Installing $$SRC -> $(DESTBIN)"; \
	if [ -w "$(dir $(DESTBIN))" ]; then cp -f "$$SRC" "$(DESTBIN).new" && mv -f "$(DESTBIN).new" "$(DESTBIN)"; \
	else echo "    ($(dir $(DESTBIN)) needs sudo)"; sudo install -m 755 "$$SRC" "$(DESTBIN)"; fi; \
	codesign --verify --verbose=1 "$(DESTBIN)" && echo "    signature OK"; \
	claude mcp remove safari --scope user >/dev/null 2>&1 || true; \
	claude mcp add safari --scope user -- "$(DESTBIN)" $(MCP_ARGS) && \
	echo "" && \
	echo "✓ Installed driver: $(DESTBIN)" && \
	echo "✓ Registered 'safari' MCP server (user scope, all projects)." && \
	echo "" && \
	echo "Next:" && \
	echo "  1. make build-extension   # then build/run it once in Xcode (see README)" && \
	echo "  2. Restart your MCP client (e.g. Claude Code) to load the safari_* tools."

# Auto mode: install the driver, register it as `safari-mcp --auto`, and install the shared
# server's LaunchAgent. Restart your MCP client sessions afterwards.
install-auto:
	$(MAKE) install MCP_ARGS=--auto
	$(MAKE) install-server

# The LaunchAgent for the shared server (auto mode). Re-running it reloads the agent, which
# also picks up a replaced binary.
install-server:
	@mkdir -p "$(dir $(LAUNCHD_PLIST))" "$(HOME)/Library/Logs"
	sed -e 's#__BIN__#$(DESTBIN)#' -e 's#__HOME__#$(HOME)#g' \
	    -e 's#<string>dev.safari-mcp.server</string>#<string>$(LAUNCHD_LABEL)</string>#' \
	    launchd/dev.safari-mcp.server.plist > "$(LAUNCHD_PLIST)"
	plutil -lint "$(LAUNCHD_PLIST)"
	-launchctl bootout gui/$$(id -u)/$(LAUNCHD_LABEL) 2>/dev/null && sleep 1
	launchctl bootstrap gui/$$(id -u) "$(LAUNCHD_PLIST)"
	@echo "✓ Loaded $(LAUNCHD_LABEL) ($(LAUNCHD_PLIST)); log: ~/Library/Logs/safari-mcp-server.log"

uninstall-server:
	-launchctl bootout gui/$$(id -u)/$(LAUNCHD_LABEL) 2>/dev/null
	rm -f "$(LAUNCHD_PLIST)"
	@echo "✓ Removed $(LAUNCHD_LABEL)."

uninstall:
	@claude mcp remove safari --scope user >/dev/null 2>&1 || true
	@if [ -w "$(dir $(DESTBIN))" ]; then rm -f "$(DESTBIN)"; else sudo rm -f "$(DESTBIN)"; fi
	@echo "✓ Removed $(DESTBIN) and unregistered 'safari'."

driver-test:
	cd driver && swift build && python3 test/protocol_selftest.py

bridge-test:
	cd driver && swift build && node test/bridge_selftest.mjs

epipe-test:
	cd driver && swift build && python3 test/epipe_selftest.py

lifetime-test:
	cd driver && swift build && python3 test/lifetime_selftest.py

auto-test:
	cd driver && swift build && node test/auto_selftest.mjs

# Needs real Safari (Automation grant, "Allow JavaScript from Apple Events", Screen Recording).
# Works only in windows it opens itself. Not part of `make test`.
safari-test:
	cd driver && swift build && python3 test/memory_soak.py && python3 test/memory_soak.py --auto \
	    && python3 test/auto_integration.py

build-driver:
	./scripts/build-driver.sh release

build-extension:
	./scripts/build-extension.sh

icons:
	python3 scripts/make-icons.py

clean:
	cd driver && swift package clean
	rm -rf app
