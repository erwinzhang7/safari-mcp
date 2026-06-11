# Safari MCP — convenience targets. Recipes use tabs (Make requirement).
.PHONY: test driver-test bridge-test build-driver build-extension install icons clean

test: driver-test bridge-test

# One command: build + sign the driver and register it as a global MCP server.
# Then run `make build-extension` and finish the Safari steps (see README).
install: build-driver
	@BIN="$$(cd driver && swift build -c release --show-bin-path)/safari-mcp"; \
	claude mcp add safari --scope user -- "$$BIN" && \
	echo "" && \
	echo "✓ Registered 'safari' MCP server (user scope, all projects):" && \
	echo "    $$BIN" && \
	echo "" && \
	echo "Next:" && \
	echo "  1. make build-extension   # then build/run it once in Xcode (see README)" && \
	echo "  2. Restart your MCP client (e.g. Claude Code) to load the safari_* tools."

driver-test:
	cd driver && swift build && python3 test/protocol_selftest.py

bridge-test:
	cd driver && swift build && node test/bridge_selftest.mjs

build-driver:
	./scripts/build-driver.sh release

build-extension:
	./scripts/build-extension.sh

icons:
	python3 scripts/make-icons.py

clean:
	cd driver && swift package clean
	rm -rf app
