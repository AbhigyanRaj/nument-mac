SHELL := /bin/zsh
.PHONY: build run release install dmg test eval logs lint fmt ext cert ship
APP := build/debug/Nument.app

build:            ## build + bundle debug app
	./Scripts/bundle.sh debug
run: build
	pkill -x Nument || true; open $(APP)
release:
	./Scripts/bundle.sh release
install:          ## optimized build → /Applications/Nument.app, native host, launch
	./Scripts/install.sh
dmg:              ## build/Nument-<version>.dmg
	./Scripts/make-dmg.sh
ship:             ## bump version, release build, DMG, Sparkle signature (no upload): make ship V=1.0.1
	./Scripts/release.sh $(V)
test:
	cd Packages/OmiCore && ../../Scripts/swift-test.sh
eval:             ## real agent + gateway LLM in a dry-run world → build/evals/<time>.json; ARGS="--filter domain:whatsapp"
	cd Packages/OmiCore && swift build -j 2 --product omi-eval && .build/debug/omi-eval --repo ../.. $(ARGS)
logs:
	log stream --style compact --predicate 'subsystem == "com.nument.app"'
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
