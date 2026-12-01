#!/bin/zsh
set -euo pipefail
cd "${0:A:h}"

build_dir="$PWD/.build/native"
sdk_path=$(xcrun --sdk macosx --show-sdk-path)
architecture=$(uname -m)
mkdir -p "$build_dir/ModuleCache"
compiler_flags=(-O -warnings-as-errors -sdk "$sdk_path" -target "$architecture-apple-macosx13.0" -module-cache-path "$build_dir/ModuleCache")
swiftc "${compiler_flags[@]}" -parse-as-library -emit-library -static -emit-module \
  -module-name ThermometerCore -emit-module-path "$build_dir/ThermometerCore.swiftmodule" \
  Sources/ThermometerCore/*.swift -o "$build_dir/libThermometerCore.a"
swiftc "${compiler_flags[@]}" -parse-as-library -I "$build_dir" -L "$build_dir" \
  -lThermometerCore Sources/Termometri/*.swift -o "$build_dir/Termometri"
app_path="$PWD/dist/Termometri.app"
mkdir -p "$app_path/Contents/MacOS"
cp Resources/Info.plist "$app_path/Contents/Info.plist"
cp "$build_dir/Termometri" "$app_path/Contents/MacOS/Termometri.next"
mv -f "$app_path/Contents/MacOS/Termometri.next" "$app_path/Contents/MacOS/Termometri"
codesign --force --sign - --identifier local.max.Termometri "$app_path"
printf '\nApp pronta: %s\n' "$app_path"
