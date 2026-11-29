VERSION := $(shell tr -d '[:space:]' < VERSION)
DIST_DIR := dist
ARCHIVE := $(DIST_DIR)/synology-jellyfin-sister-laptop-$(VERSION).tar.gz

.PHONY: all lint validate test package clean iso

all: validate test

lint:
	@echo "[LINT] Checking Bash syntax..."
	@for f in host-hp/scripts/*.sh tests/*.sh; do \
		bash -n "$$f" || exit 1; \
	done
	@if command -v shellcheck >/dev/null 2>&1; then \
		shellcheck host-hp/scripts/*.sh tests/*.sh; \
	else \
		echo "[WARN] shellcheck not installed; skipped shellcheck"; \
	fi

validate: lint
	@echo "[VALIDATE] Validating Compose stacks & laptop host configurations..."
	python3 tests/test_compose_syntax.py

test: validate
	bash tests/run_all.sh

package: test
	mkdir -p $(DIST_DIR)
	tar --exclude='./dist' --exclude='./.git' -czf $(ARCHIVE) .
	(cd $(DIST_DIR) && sha256sum "$$(basename $(ARCHIVE))" > SHA256SUMS)
	@echo "[PASS] Packaged $(ARCHIVE)"

clean:
	rm -rf $(DIST_DIR)

iso:
	bash host-hp/scripts/build-bootable-iso.sh
