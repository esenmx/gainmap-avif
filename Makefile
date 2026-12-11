.DEFAULT_GOAL := help
.PHONY: help build test install clean

PREFIX ?= $(HOME)/.local

help: ## List available commands
	@grep -E '^[a-z-]+:.*##' $(MAKEFILE_LIST) | awk -F ':.*## ' '{printf "  \033[36m%-10s\033[0m %s\n", $$1, $$2}'

build: ## Build the release binary into .build/release/
	swift build -c release

test: ## Run the tests (they encode through the installed libavif)
	swift test

install: build ## Build, then copy the binary to $(PREFIX)/bin (PREFIX=~/.local)
	install -d $(PREFIX)/bin
	install -m 755 .build/release/gainmap-avif $(PREFIX)/bin/gainmap-avif

clean: ## Remove build output
	swift package clean
