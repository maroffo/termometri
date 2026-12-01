#!/bin/zsh
set -euo pipefail
cd "${0:A:h}"

developer_path=/Applications/Xcode.app/Contents/Developer
if [[ -x "$developer_path/Toolchains/XcodeDefault.xctoolchain/usr/bin/swiftc" ]]; then
  # The complete toolchain includes the Intel runtime compatibility libraries.
  swift_compiler="$developer_path/Toolchains/XcodeDefault.xctoolchain/usr/bin/swiftc"
  sdk_path=$(DEVELOPER_DIR="$developer_path" xcrun --sdk macosx --show-sdk-path)
else
  swift_compiler=$(xcrun --find swiftc)
  sdk_path=$(xcrun --sdk macosx --show-sdk-path)
fi
build_dir="$PWD/.build/universal"
app_path="$PWD/dist/universal/Termometri.app"

for architecture in arm64 x86_64; do
  architecture_dir="$build_dir/$architecture"
  mkdir -p "$architecture_dir/ModuleCache"
  compiler_flags=(-O -warnings-as-errors -sdk "$sdk_path" -target "$architecture-apple-macosx13.0" -module-cache-path "$architecture_dir/ModuleCache")
  "$swift_compiler" "${compiler_flags[@]}" -parse-as-library -emit-library -static -emit-module \
    -module-name ThermometerCore -emit-module-path "$architecture_dir/ThermometerCore.swiftmodule" \
    Sources/ThermometerCore/*.swift -o "$architecture_dir/libThermometerCore.a"
  "$swift_compiler" "${compiler_flags[@]}" -Xlinker -fatal_warnings -parse-as-library -I "$architecture_dir" -L "$architecture_dir" \
    -lThermometerCore Sources/Termometri/*.swift -o "$architecture_dir/Termometri"
done

mkdir -p "$app_path/Contents/MacOS"
cp Resources/Info.plist "$app_path/Contents/Info.plist"
lipo -create "$build_dir/arm64/Termometri" "$build_dir/x86_64/Termometri" \
  -output "$app_path/Contents/MacOS/Termometri.next"
mv -f "$app_path/Contents/MacOS/Termometri.next" "$app_path/Contents/MacOS/Termometri"
codesign --force --sign - --identifier local.max.Termometri "$app_path"
codesign --verify --strict "$app_path"
for architecture in arm64 x86_64; do
  lipo "$app_path/Contents/MacOS/Termometri" -verify_arch "$architecture"
done
ditto -c -k --sequesterRsrc --keepParent "$app_path" "$PWD/dist/Termometri-universal.zip"
printf '\nPacchetto universale pronto: %s\n' "$PWD/dist/Termometri-universal.zip"
