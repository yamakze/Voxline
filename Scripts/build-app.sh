#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ "${1:-}" == --help ]]; then
    echo "Usage: Scripts/build-app.sh [debug|release]"
    echo "VOXLINE_MAC_ARCHS: host architecture (default), or 'arm64 x86_64'"
    echo "VOXLINE_MAC_SIGN_IDENTITY: fixed certificate name/SHA-1, or '-' for ad-hoc"
    exit 0
fi
if (( $# > 1 )); then echo "Too many arguments; use --help." >&2; exit 2; fi
configuration="${1:-debug}"
case "$configuration" in
    debug|release) ;;
    *) echo "Usage: Scripts/build-app.sh [debug|release]" >&2; exit 2 ;;
esac
Scripts/build-tinyasr.sh
export VOXLINE_MAC_SIGN_IDENTITY
VOXLINE_MAC_SIGN_IDENTITY=$(python3 Scripts/lib/build-metadata.py mac-signing)
export VOXLINE_BUILD_VERSION
VOXLINE_BUILD_VERSION=$(python3 Scripts/lib/build-metadata.py version)
binary_directories=()
read -r -a architectures <<< "${VOXLINE_MAC_ARCHS:-$(uname -m)}"
emit_localization="${VOXLINE_EMIT_LOCALIZED_STRINGS:-0}"
localization_directory="$PWD/.build/localization/mac/$configuration"
if [[ "$emit_localization" == "1" ]]; then
    # Incremental builds keep the compiler output for source files they reuse.
    mkdir -p "$localization_directory"
fi
for index in "${!architectures[@]}"; do
    architecture="${architectures[$index]}"
    swift_flags=(--configuration "$configuration" --product Voxline --arch "$architecture")
    if [[ "$emit_localization" == "1" && "$index" -eq 0 ]]; then
        swift_flags+=(-Xswiftc -emit-localized-strings -Xswiftc -emit-localized-strings-path -Xswiftc "$localization_directory")
    fi
    products=$(swift build --configuration "$configuration" --arch "$architecture" --show-bin-path)
    if [[ "$products" == "$PWD/.build/out/Products/"* ]]; then
        # Swift Build shares a product directory across architectures and emits
        # localized strings in each target's intermediate directory.
        for extra in "${architectures[@]:1}"; do swift_flags+=(--arch "$extra"); done
        swift build "${swift_flags[@]}"
        binary_directories+=("$products")
        if [[ "$emit_localization" == "1" ]]; then
            find ".build/out/Intermediates.noindex/Voxline.build/${products##*/}" \
                -path "*/Objects-normal/$architecture/*.stringsdata" -exec cp {} "$localization_directory/" \;
        fi
        break
    fi
    swift build "${swift_flags[@]}"
    binary_directories+=("$products")
done
python3 Scripts/lib/package-app.py "$configuration" "${binary_directories[@]}"
