# AnyMount: "make" builds build/AnyMount.app, which contains everything.

APP      := build/AnyMount.app
CONTENTS := $(APP)/Contents
PREFIX   ?= /usr/local
APPS     ?= /Applications
# "-" signs for this Mac only. Use a Developer ID to give the app to others.
IDENTITY ?= -

GUEST_SOURCES := $(shell find guest -name '*.go' -o -name 'go.*' -o -name '*.pub')

.PHONY: all app guest swift test test-unit test-integration install uninstall clean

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
	cp "$$(swift build -c release --show-bin-path)/AnyMountApp" $(CONTENTS)/MacOS/
	cp "$$(swift build -c release --show-bin-path)/anymount" $(CONTENTS)/Helpers/
	cp -R build/guest $(CONTENTS)/Resources/guest
	codesign --force --options runtime --sign "$(IDENTITY)" \
		--entitlements Resources/anymount.entitlements $(CONTENTS)/Helpers/anymount
	codesign --force --options runtime --sign "$(IDENTITY)" $(APP)
	@echo "Built $(APP)"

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
