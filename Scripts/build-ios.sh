#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
if [[ "${1:-}" == --help ]]; then
    echo "Usage: Scripts/build-ios.sh [simulator|device] [debug|release] [destination]"
    exit 0
fi
if (( $# > 3 )); then
    echo "Too many arguments; use --help." >&2
    exit 2
fi
platform="${1:-simulator}"
signing_arguments=()
configuration="${2:-debug}"
case "$platform" in
    simulator)
        destination="${3:-generic/platform=iOS Simulator}"; sdk=iphonesimulator
        signing_arguments=(CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=-)
        ;;
    device)
        destination="generic/platform=iOS"; sdk=iphoneos
        signing_arguments=(CODE_SIGNING_ALLOWED=NO)
        ;;
    *) echo "Usage: Scripts/build-ios.sh [simulator|device] [debug|release] [destination]" >&2; exit 2 ;;
esac
case "$configuration" in
    debug) xcode_configuration=Debug ;;
    release) xcode_configuration=Release ;;
    *) echo "Configuration must be debug or release." >&2; exit 2 ;;
esac
Scripts/build-tinyasr.sh

actions=(build)
if [[ -n "${VOXLINE_UI_ACTION:-}" ]]; then
    [[ "$platform/$configuration" == simulator/debug ]] || exit 1
    signing_arguments+=(COMPILER_INDEX_STORE_ENABLE=NO)
    if [[ "$VOXLINE_UI_ACTION" == test ]]; then
        signing_arguments+=(VOXLINE_UI_SUFFIX=.uitest)
        actions=(test -parallel-testing-enabled NO
            -resultBundlePath "$PWD/.build/ios/ui/Test.xcresult")
        case "${IOS_TEST_SCOPE:-all}" in
            all) target= ;;
            unit) target=VoxlineIOSTests ;;
            ui) target=VoxlineIOSUITests ;;
            *) echo "Expected IOS_TEST_SCOPE=all, unit or ui" >&2; exit 2 ;;
        esac
        if [[ -n "${FILTER:-}" ]]; then
            if [[ "$FILTER" == VoxlineIOS*Tests/* ]]; then
                target="$FILTER"
            elif [[ -n "$target" ]]; then
                target="$target/$FILTER"
            else
                echo "Use FILTER=VoxlineIOSTests/Suite or FILTER=VoxlineIOSUITests/Suite" >&2
                exit 2
            fi
        fi
        if [[ -n "$target" ]]; then actions+=("-only-testing:$target"); fi
    else
        signing_arguments+=(VOXLINE_UI_SUFFIX=.preview)
    fi
fi
mkdir -p ".build/ios/$platform"
build_version=$(python3 Scripts/lib/build-metadata.py version)
build_started=$SECONDS
xcodebuild -project Voxline.xcodeproj -scheme VoxlineIOS \
    -configuration "$xcode_configuration" -destination "$destination" \
    -derivedDataPath "$PWD/.build/ios/$platform/DerivedData" \
    "${signing_arguments[@]}" CURRENT_PROJECT_VERSION="$build_version" -showBuildTimingSummary "${actions[@]}" \
    2>&1 | tee ".build/ios/$platform/build.log"

echo "构建耗时：$((SECONDS - build_started)) 秒"
echo "构建完成：.build/ios/$platform/DerivedData/Build/Products/$xcode_configuration-$sdk/Voxline.app"
echo "Build: $build_version"
