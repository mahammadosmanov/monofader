APP = build/monofader.app
# A stable signing identity keeps the audio permission across rebuilds; "-" is ad-hoc.
IDENTITY ?= $(shell security find-identity -v -p codesigning | awk '/Apple Development/ {print $$2; exit}')

app:
	swift build -c release
	rm -rf $(APP)
	mkdir -p $(APP)/Contents/MacOS
	cp "$$(swift build -c release --show-bin-path)/monofader" $(APP)/Contents/MacOS/
	cp Info.plist $(APP)/Contents/
	codesign --force --sign "$(or $(IDENTITY),-)" $(APP)

run: app
	open $(APP)

install: app
	rm -rf /Applications/monofader.app
	ditto $(APP) /Applications/monofader.app

.PHONY: app run install
