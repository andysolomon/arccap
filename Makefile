APP = ArcCap
# Self-signed identity kept in the login keychain; a stable signature means
# the Screen Recording TCC grant survives rebuilds. Falls back to ad-hoc.
IDENTITY = ArcCap Dev

.PHONY: all build app run clean

all: app

build:
	swift build -c release

app: build
	rm -rf $(APP).app
	mkdir -p $(APP).app/Contents/MacOS
	cp .build/release/$(APP) $(APP).app/Contents/MacOS/$(APP)
	cp Resources/Info.plist $(APP).app/Contents/Info.plist
	codesign --force --sign "$(IDENTITY)" $(APP).app || codesign --force --sign - $(APP).app

run: app
	open $(APP).app

clean:
	rm -rf .build $(APP).app
