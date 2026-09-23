# sleepguard: the project's commands, in one place.
# Build, test and lint as yourself. Only `run` uses sudo.
# Run it inside the package, or from anywhere with `make -C path/to/sleepguard <target>`.

MAKEFLAGS += --no-print-directory
PACKAGE  := $(CURDIR)
MAKEFILE := $(CURDIR)/Makefile
BINARY   := $(PACKAGE)/.build/release/sleepguard
SOURCES  := "$(PACKAGE)/Package.swift" "$(PACKAGE)/Sources" "$(PACKAGE)/Tests"

.DEFAULT_GOAL := help
.NOTPARALLEL:
.PHONY: help build run test test-fast lint format check clean as-user

help:  ## List these targets
	 @awk 'BEGIN { FS = ":.*## " } /^[a-z][a-z-]*:.*## / { printf "  make %-10s %s\n", $$1, $$2 }' "$(MAKEFILE)"

build: as-user  ## Build the release binary
	 swift build --package-path "$(PACKAGE)" -c release

run: build  ## Run it under sudo: it sets the kernel flag and writes /var/db/sleepguard.state
	 sudo "$(BINARY)"

test: as-user  ## Run every test, about 40 s
	 swift test --package-path "$(PACKAGE)"

test-fast: as-user  ## Run the unit tests only, without the black-box process tests
	 swift test --package-path "$(PACKAGE)" --skip ProcessTests

lint: as-user  ## Check the formatting; warnings are errors
	 swift format lint --strict --recursive $(SOURCES)

format: as-user  ## Rewrite the sources in this project's format
	 swift format format --in-place --recursive $(SOURCES)

check: build test lint  ## Everything that must pass before the work is done

clean: as-user  ## Remove the build products
	 swift package clean --package-path "$(PACKAGE)"

# As root, a build or a rewrite leaves root-owned files behind, the process tests skip
# themselves, and the test hook is refused. Only `run` needs sudo,
# and it builds as you first.
as-user:
	 @if [ "$$(id -u)" = 0 ]; then echo "make: run this as yourself, not as root" >&2; exit 1; fi
