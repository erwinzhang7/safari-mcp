# Safari MCP — convenience targets. Recipes use tabs (Make requirement).
.PHONY: test driver-test bridge-test epipe-test build-driver build-extension install uninstall icons clean

# Where the driver binary is permanently installed, decoupled from this checkout so the
# dev directory stays disposable. Override with PREFIX=... or DESTBIN=...
PREFIX ?= /usr/local
DESTBIN ?= $(PREFIX)/bin/safari-mcp
# Stable signing identity so TCC remembers the Automation grant across rebuilds.
SIGN_IDENTITY ?= NotchApp Dev

test: driver-test bridge-test epipe-test

# One command: build+sign the driver, copy it OUT of .build/ to $(DESTBIN), and register
# it as a global (user-scope) MCP server. Uses sudo only if $(DESTBIN)'s dir isn't writable.
install:
	SMCP_SIGN_IDENTITY="$(SIGN_IDENTITY)" ./scripts/build-driver.sh release
	@SRC="$$(cd driver && swift build -c release --show-bin-path)/safari-mcp"; \
	echo "==> Installing $$SRC -> $(DESTBIN)"; \
	if [ -w "$(dir $(DESTBIN))" ]; then cp -f "$$SRC" "$(DESTBIN)"; \
	else echo "    ($(dir $(DESTBIN)) needs sudo)"; sudo install -m 755 "$$SRC" "$(DESTBIN)"; fi; \
	codesign --verify --verbose=1 "$(DESTBIN)" && echo "    signature OK"; \
	claude mcp remove safari --scope user >/dev/null 2>&1 || true; \
	claude mcp add safari --scope user -- "$(DESTBIN)" && \
	echo "" && \
	echo "✓ Installed driver: $(DESTBIN)" && \
	echo "✓ Registered 'safari' MCP server (user scope, all projects)." && \
	echo "" && \
	echo "Next:" && \
	echo "  1. make build-extension   # then build/run it once in Xcode (see README)" && \
	echo "  2. Restart your MCP client (e.g. Claude Code) to load the safari_* tools."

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

build-driver:
	./scripts/build-driver.sh release

build-extension:
	./scripts/build-extension.sh

icons:
	python3 scripts/make-icons.py

clean:
	cd driver && swift package clean
	rm -rf app
