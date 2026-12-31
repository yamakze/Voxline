#!/bin/bash
# Compile only the pinned C API. The upstream repository also contains >1 GiB of models.
set -euo pipefail
export PATH="$HOME/.cargo/bin:$PATH"
cd "$(dirname "$0")/.."
revision=c2e03f26442ab2e4b9e14c3919a85eede2f86d84
rust=1.94.0
root="$PWD/.build/tinyasr"
output="$root/CTinyASR.xcframework"
key="$revision-$rust-$(shasum -a 256 "$0" | cut -d' ' -f1)"
if [[ -f "$root/version" && "$(cat "$root/version")" == "$key" && -d "$output" ]]; then exit 0; fi
command -v rustup >/dev/null || { echo "Install rustup to build TinyASR (see docs/tinyasr.md)." >&2; exit 1; }
mkdir -p "$root"
work=$(mktemp -d "$root/build.XXXXXX")
trap 'rm -rf "$work"' EXIT
cd "$work"
git init -q
git remote add origin https://github.com/dkaraush/tinyasr.git
git -c remote.origin.promisor=true fetch -q --filter=blob:none --depth=1 origin "$revision"
git checkout -q FETCH_HEAD -- src include Cargo.toml LICENSE
targets=(aarch64-apple-darwin x86_64-apple-darwin aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios)
rustup toolchain install "$rust" --profile minimal --no-self-update --target "$(IFS=,; echo "${targets[*]}")"
export MACOSX_DEPLOYMENT_TARGET=26.0 IPHONEOS_DEPLOYMENT_TARGET=18.0
for target in "${targets[@]}"; do
    cargo +"$rust" build --offline --release --lib --features c-api --target "$target"
done
mkdir macos iphoneos iphonesimulator
lipo -create target/{aarch64,x86_64}-apple-darwin/release/libtinyasr.a -output macos/libCTinyASR.a
cp target/aarch64-apple-ios/release/libtinyasr.a iphoneos/libCTinyASR.a
lipo -create target/{aarch64-apple-ios-sim,x86_64-apple-ios}/release/libtinyasr.a -output iphonesimulator/libCTinyASR.a
echo 'module CTinyASR { header "tinyasr.h" export * }' > include/module.modulemap
xcodebuild -create-xcframework -library macos/libCTinyASR.a -headers include \
    -library iphoneos/libCTinyASR.a -headers include -library iphonesimulator/libCTinyASR.a -headers include \
    -output "$work/CTinyASR.xcframework"
rm -rf "$output"
mv CTinyASR.xcframework "$output"
echo "$key" > "$root/version"
