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
  Tests/HeaterRuleTests.swift -o "$build_dir/HeaterRuleTests"
"$build_dir/HeaterRuleTests"
swiftc -parse-as-library -warnings-as-errors -module-cache-path "$build_dir/ModuleCache" \
  -I "$build_dir" -L "$build_dir" -lThermometerCore \
  Tests/WeatherKitTests.swift -o "$build_dir/WeatherKitTests"
"$build_dir/WeatherKitTests"
swiftc -parse-as-library -warnings-as-errors -module-cache-path "$build_dir/ModuleCache" \
  -I "$build_dir" -L "$build_dir" -lThermometerCore \
  Sources/Termometri/StationKeychain.swift Sources/Termometri/WeatherService.swift Sources/Termometri/PWSSharing.swift \
  Tests/TestDefaults.swift Tests/PWSSharingTests.swift -o "$build_dir/PWSSharingTests"
"$build_dir/PWSSharingTests"
swiftc -parse-as-library -warnings-as-errors -module-cache-path "$build_dir/ModuleCache" \
  -I "$build_dir" -L "$build_dir" -lThermometerCore \
  Sources/Termometri/WeatherKeychain.swift Sources/Termometri/AppleWeather.swift \
  Tests/TestDefaults.swift Tests/AppleWeatherTests.swift -o "$build_dir/AppleWeatherTests"
"$build_dir/AppleWeatherTests"
swiftc -parse-as-library -warnings-as-errors -module-cache-path "$build_dir/ModuleCache" \
  Sources/Termometri/WeatherService.swift Sources/Termometri/SettingsSection.swift \
  Tests/SettingsTests.swift -o "$build_dir/SettingsTests"
"$build_dir/SettingsTests"
# The DIRIGERA tests reach internal pieces (transport, pin, session) through @testable,
# so they link a separate debug build of ThermometerCore; the app keeps the optimized one.
testable_dir="$build_dir/testable"
mkdir -p "$testable_dir"
swiftc -parse-as-library -warnings-as-errors -Onone -enable-testing -module-cache-path "$build_dir/ModuleCache" \
  -emit-library -static -emit-module -module-name ThermometerCore \
  -emit-module-path "$testable_dir/ThermometerCore.swiftmodule" \
  Sources/ThermometerCore/*.swift -o "$testable_dir/libThermometerCore.a"
swiftc -parse-as-library -warnings-as-errors -module-cache-path "$build_dir/ModuleCache" \
  -I "$testable_dir" -L "$testable_dir" -lThermometerCore \
  Sources/Termometri/DirigeraKeychain.swift Sources/Termometri/DirigeraConnection.swift \
  Tests/TestDefaults.swift Tests/DirigeraTests.swift -o "$build_dir/DirigeraTests"
"$build_dir/DirigeraTests"
swiftc -parse-as-library -warnings-as-errors -module-cache-path "$build_dir/ModuleCache" \
  -I "$testable_dir" -L "$testable_dir" -lThermometerCore \
  Sources/Termometri/HeaterAutomation.swift \
  Tests/TestDefaults.swift Tests/HeaterAutomationTests.swift -o "$build_dir/HeaterAutomationTests"
"$build_dir/HeaterAutomationTests"
swiftc -parse-as-library -warnings-as-errors -module-cache-path "$build_dir/ModuleCache" \
  -I "$build_dir" -L "$build_dir" -lThermometerCore \
  Sources/Termometri/PresenceMonitor.swift \
  Tests/TestDefaults.swift Tests/PresenceTests.swift -o "$build_dir/PresenceTests"
"$build_dir/PresenceTests"
swiftc -parse-as-library -warnings-as-errors -module-cache-path "$build_dir/ModuleCache" \
  -I "$build_dir" -L "$build_dir" -lThermometerCore \
  Sources/Termometri/RoomLog.swift Tests/RoomLogTests.swift -o "$build_dir/RoomLogTests"
"$build_dir/RoomLogTests"
plutil -lint dist/Termometri.app/Contents/Info.plist
codesign --verify --strict dist/Termometri.app
