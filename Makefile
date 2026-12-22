# AnyMount: "make" builds build/AnyMount.app, which contains everything.

APP      := build/AnyMount.app
CONTENTS := $(APP)/Contents
PREFIX   ?= /usr/local
APPS     ?= /Applications
# "-" signs for this Mac only. Use a Developer ID to give the app to others.
IDENTITY ?= -

VERSION := $(shell sed -n 's/.* version: "\([0-9.]*\)".*/\1/p' Sources/anymount/AnyMount.swift)
ZIP     := build/AnyMount-$(VERSION).zip

GUEST_SOURCES := $(shell find guest -name '*.go' -o -name 'go.*' -o -name '*.pub')

.PHONY: all app zip version release-notes guest swift test test-unit test-integration install uninstall clean

all: app

guest: build/guest/manifest.json
build/guest/manifest.json: $(GUEST_SOURCES) scripts/build-guest.sh
	scripts/build-guest.sh

swift:
	swift build -c release

app: guest swift
	rm -rf $(APP)
	mkdir -p $(CONTENTS)/MacOS $(CONTENTS)/Helpers $(CONTENTS)/Resources
	cp Resources/Info.plist $(CONTENTS)/
	plutil -insert CFBundleShortVersionString -string "$(VERSION)" $(CONTENTS)/Info.plist
	plutil -insert CFBundleVersion -string "$(VERSION)" $(CONTENTS)/Info.plist
	cp "$$(swift build -c release --show-bin-path)/AnyMountApp" $(CONTENTS)/MacOS/
	cp "$$(swift build -c release --show-bin-path)/anymount" $(CONTENTS)/Helpers/
	cp -R build/guest $(CONTENTS)/Resources/guest
	mkdir $(CONTENTS)/Resources/Licenses
	cp licenses/*.txt $(CONTENTS)/Resources/Licenses/
	cp LICENSE $(CONTENTS)/Resources/Licenses/AnyMount.txt
	mv $(CONTENTS)/Resources/guest/THIRD-PARTY.txt $(CONTENTS)/Resources/Licenses/
	@# AppIcon.icon opens in Icon Composer, which comes with Xcode.
	xcrun actool Resources/AppIcon.icon --compile $(CONTENTS)/Resources --app-icon AppIcon \
		--platform macosx --minimum-deployment-target 14.0 \
		--output-partial-info-plist build/icon.plist --output-format human-readable-text --errors
	@test -f $(CONTENTS)/Resources/Assets.car -a -f $(CONTENTS)/Resources/AppIcon.icns
	codesign --force --options runtime --sign "$(IDENTITY)" \
		--entitlements Resources/anymount.entitlements $(CONTENTS)/Helpers/anymount
	codesign --force --options runtime --sign "$(IDENTITY)" $(APP)
	@echo "Built $(APP)"

# The download for a release, with its checksum.
zip: app
	rm -f build/AnyMount-*.zip*
	ditto -c -k --keepParent $(APP) $(ZIP)
	cd build && shasum -a 256 $(notdir $(ZIP)) > $(notdir $(ZIP)).sha256

version:
	@echo $(VERSION)

# This version's part of the change log, and how to install it.
release-notes:
	@notes=$$(awk '/^## / {on = ($$2 == "$(VERSION)"); next} on && (NF || started) {started = 1; print}' CHANGELOG.md); \
	test -n "$$notes" || { echo "CHANGELOG.md says nothing about $(VERSION)." >&2; exit 1; }; \
	echo "$$notes"; cat .github/install.md

test: test-unit test-integration

test-unit:
	cd guest && go vet ./cmd/mkguest && GOOS=linux GOARCH=arm64 go vet ./cmd/agent
	swift test

test-integration: guest
	scripts/dev-build.sh
	Tests/integration/run.py

# Only copies, so that "sudo make install" leaves no root-owned build files.
install:
	@test -d $(APP) || { echo 'Run "make" first.'; exit 1; }
	rm -rf "$(APPS)/AnyMount.app"
	cp -R $(APP) "$(APPS)/"
	mkdir -p "$(PREFIX)/bin"
	ln -sf "$(APPS)/AnyMount.app/Contents/Helpers/anymount" "$(PREFIX)/bin/anymount"

uninstall:
	rm -rf "$(APPS)/AnyMount.app"
	rm -f "$(PREFIX)/bin/anymount"

clean:
	rm -rf build .build
