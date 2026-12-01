# dispctl build entry points: the Swift build + test loop, and a signed install into ~/.local/bin.

APP_NAME   := dispctl
IDENTIFIER := zip.tanner.dispctl
DIST       := dist
RELEASE    := .build/release
PREFIX     ?= $(HOME)/.local
BINDIR     := $(PREFIX)/bin

.PHONY: build release test sign zip install uninstall clean print-version

build:
	swift build

release:
	swift build -c release

test:
	swift test

# --- Signing -------------------------------------------------------------------------------------
# Signed with the self-signed `dispctl` certificate when it's in the login keychain, so every build
# has the same identity (`identifier "zip.tanner.dispctl" and certificate leaf = H"…"`) rather than
# an ad-hoc cdhash that's new each rebuild. The watchdog is a login item, and Background Task
# Management keeps track of it by that identity. The certificate's p12 is backed up outside the
# repo. Ad hoc is the fallback when the certificate isn't there. A real identity also turns on the
# hardened runtime.
#
# By hash, since codesign matches a name as a substring.
ifeq ($(origin CODESIGN_IDENTITY),undefined)
  DISPCTL_CERT      := $(shell security find-identity -p codesigning 2>/dev/null | awk '/"dispctl"/ { print $$2; exit }')
  CODESIGN_IDENTITY := $(or $(DISPCTL_CERT),-)
  TIMESTAMP         := --timestamp=none
else
  TIMESTAMP         := --timestamp
endif

ifeq ($(CODESIGN_IDENTITY),-)
  SIGN_FLAGS :=
else
  SIGN_FLAGS := --options runtime $(TIMESTAMP)
endif

# A signed copy in $(DIST), leaving SwiftPM's own build product alone.
sign: release
	@mkdir -p $(DIST)
	cp $(RELEASE)/$(APP_NAME) $(DIST)/$(APP_NAME)
	codesign --force --sign "$(CODESIGN_IDENTITY)" --identifier $(IDENTIFIER) $(SIGN_FLAGS) $(DIST)/$(APP_NAME)
	@codesign -d -r- $(DIST)/$(APP_NAME) 2>&1 | sed -n 's/^designated => /signed: /p'

# --- Version -------------------------------------------------------------------------------------
# The git tag is the only version authority; nothing in the tree carries a number. A tagged commit
# builds `0.2.0`, anything else builds what `git describe` says, and outside a checkout `0.0.0`.
GIT_DESCRIBE := $(shell git describe --tags --match 'v[0-9]*' --dirty 2>/dev/null)
VERSION      ?= $(if $(GIT_DESCRIBE),$(patsubst v%,%,$(GIT_DESCRIBE)),0.0.0)

print-version:
	@echo $(VERSION)

# --- The release archive -------------------------------------------------------------------------
# The binary `make sign` left in $(DIST), alone at the root of the zip, where the Homebrew cask's
# `binary` stanza expects it. Doesn't depend on `sign`, so a release can sign with the identity it
# passes once, and `make zip` doesn't quietly re-sign with whatever this machine has.
ZIP_NAME ?= $(APP_NAME)-$(VERSION).zip
ZIP      := $(DIST)/$(ZIP_NAME)

zip:
	rm -f $(ZIP)
	ditto -c -k $(DIST)/$(APP_NAME) $(ZIP)
	@shasum -a 256 $(ZIP)

# Replaced by rename, never overwritten in place: the watchdog runs this file, and rewriting the
# pages of a running signed binary gets it killed for an invalid signature. `dispctl install` then
# restarts the watchdog onto the new file (and registers the LaunchAgent the first time).
install: sign
	@mkdir -p $(BINDIR)
	cp $(DIST)/$(APP_NAME) $(BINDIR)/.$(APP_NAME).new
	mv -f $(BINDIR)/.$(APP_NAME).new $(BINDIR)/$(APP_NAME)
	$(BINDIR)/$(APP_NAME) install

uninstall:
	-$(BINDIR)/$(APP_NAME) uninstall
	rm -f $(BINDIR)/$(APP_NAME)

clean:
	swift package clean
	rm -rf $(DIST)
