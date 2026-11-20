SHELL := /bin/zsh
.PHONY: build run release install dmg test logs lint fmt ext cert
APP := build/debug/Omi.app

build:            ## build + bundle debug app
	./Scripts/bundle.sh debug
run: build
	pkill -x Omi || true; open $(APP)
release:
	./Scripts/bundle.sh release
install:          ## optimized build → /Applications/Omi.app, native host, launch
	./Scripts/install.sh
dmg:              ## build/Omi-<version>.dmg
	./Scripts/make-dmg.sh
test:
	cd Packages/OmiCore && ../../Scripts/swift-test.sh
logs:
	log stream --style compact --predicate 'subsystem == "com.voicely.omi"'
lint:
	swiftlint --quiet || true
fmt:
	swift-format format -r -i App NativeHost Packages/OmiCore/Sources
ext:
	cd Extension/chrome && bun install && bun run build.ts
cert:             ## one-time: create the local code-signing identity
	./Scripts/make-signing-cert.sh
host:             ## register the Chrome native-messaging host (debug build)
	./Scripts/install-native-host.sh debug
