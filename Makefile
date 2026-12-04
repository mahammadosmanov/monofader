APP = build/monofader.app
ARCHS ?=
# A stable signing identity keeps the audio permission across rebuilds; "-" is ad-hoc.
IDENTITY ?= $(shell security find-identity -v -p codesigning | awk '/Apple Development/ {print $$2; exit}')

app:
	swift build -c release $(ARCHS)
	rm -rf $(APP)
	mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Resources
	cp "$$(swift build -c release $(ARCHS) --show-bin-path)/monofader" $(APP)/Contents/MacOS/
	cp Info.plist $(APP)/Contents/
	cp Resources/monofader.icns $(APP)/Contents/Resources/
	codesign --force --sign "$(or $(IDENTITY),-)" $(APP)

run: app
	open $(APP)

install: app
	rm -rf /Applications/monofader.app
	ditto $(APP) /Applications/monofader.app

.PHONY: app run install
