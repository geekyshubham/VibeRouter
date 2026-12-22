.PHONY: help build app install install-cli run test clean

CLI_INSTALL_DIR ?= $(HOME)/.local/bin
INSTALLED_APP := /Applications/VibeRouter.app

help: ## Show this help message
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "  %-14s %s\n", $$1, $$2}'

build: ## Compile the app for debugging
	cd src && swift build

app: ## Build VibeRouter.app (needs Go and Node.js the first time)
	./create-app-bundle.sh

install: app ## Build and install to /Applications, with the viberouter command
	@if pgrep -xq CLIProxyMenuBar; then echo "Quit VibeRouter first, then run make install again."; exit 1; fi
	rm -rf "$(INSTALLED_APP)"
	ditto VibeRouter.app "$(INSTALLED_APP)"
	@mkdir -p "$(CLI_INSTALL_DIR)"
	ln -sfn "$(INSTALLED_APP)/Contents/MacOS/viberouter" "$(CLI_INSTALL_DIR)/viberouter"

install-cli: app ## Link the viberouter command to the copy in this folder (CLI_INSTALL_DIR=~/.local/bin)
	@mkdir -p "$(CLI_INSTALL_DIR)"
	ln -sfn "$(CURDIR)/VibeRouter.app/Contents/MacOS/viberouter" "$(CLI_INSTALL_DIR)/viberouter"

run: app ## Build and open the app
	open VibeRouter.app

test: ## Run the Swift, Go and console tests
	@if xcode-select -p | grep -q Xcode; then cd src && swift test; else python3 scripts/verify-account-isolation.py; fi
	cd third_party/CLIProxyAPI && go test ./...
	cd management-ui && npm ci && npm run build

clean: ## Delete everything the build creates
	rm -rf src/.build VibeRouter.app dist management-ui/dist src/Sources/Resources/cli-proxy-api-plus
