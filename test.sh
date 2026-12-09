#!/bin/zsh
set -euo pipefail
cd "${0:A:h}"

zsh build.sh
build_dir="$PWD/.build/native"
swiftc -parse-as-library -warnings-as-errors -module-cache-path "$build_dir/ModuleCache" \
  -I "$build_dir" -L "$build_dir" -lThermometerCore \
  Tests/ThermometerCoreTests.swift -o "$build_dir/ThermometerCoreTests"
"$build_dir/ThermometerCoreTests"
swiftc -parse-as-library -warnings-as-errors -module-cache-path "$build_dir/ModuleCache" \
  -I "$build_dir" -L "$build_dir" -lThermometerCore \
  Sources/Termometri/StationKeychain.swift Sources/Termometri/PWSSharing.swift \
  Tests/PWSSharingTests.swift -o "$build_dir/PWSSharingTests"
"$build_dir/PWSSharingTests"
swiftc -parse-as-library -warnings-as-errors -module-cache-path "$build_dir/ModuleCache" \
  -I "$build_dir" -L "$build_dir" -lThermometerCore \
  Sources/Termometri/DirigeraKeychain.swift Sources/Termometri/DirigeraConnection.swift \
  Tests/DirigeraTests.swift -o "$build_dir/DirigeraTests"
"$build_dir/DirigeraTests"
plutil -lint dist/Termometri.app/Contents/Info.plist
codesign --verify --strict dist/Termometri.app
