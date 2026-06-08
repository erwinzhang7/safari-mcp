# Safari MCP — convenience targets. Recipes use tabs (Make requirement).
.PHONY: test driver-test bridge-test build-driver build-extension icons clean

test: driver-test bridge-test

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
