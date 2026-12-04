# ABOUTME: Local quality gates for Termometri: unit tests, whitespace check, app bundle check
# ABOUTME: Bluetooth readings need real sensors and stay a manual check (see README, Test)

.PHONY: check test-e2e

check:
	zsh test.sh
	git diff --check

# Builds and inspects the bundle without launching it: a second running copy
# would read the sensors and share readings alongside the installed app.
test-e2e:
	zsh build.sh
	test "$$(lipo -archs dist/Termometri.app/Contents/MacOS/Termometri)" = arm64
	plutil -lint dist/Termometri.app/Contents/Info.plist
	codesign --verify --strict dist/Termometri.app
