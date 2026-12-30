#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
if [[ "${1:-}" == --help ]]; then
    echo "Usage: Scripts/compile_and_run_ios.sh [simulator-UDID] [debug|release] | --list"
    exit 0
fi
if [[ "${1:-}" == --list ]]; then
    xcrun simctl list devices available
    exit
fi
if (( $# > 5 )); then
    echo "Usage: Scripts/compile_and_run_ios.sh [simulator-UDID] [debug|release] | --list" >&2
    exit 2
fi

device_id="${1:-}"
configuration="${2:-debug}"
case "$configuration" in
    debug|release) ;;
    *) echo "Configuration must be debug or release." >&2; exit 2 ;;
esac
action="${3:-ios-run}"
scene="${4:-tasks}"
shot="${5:-after}"
model="iPhone 17e"
bundle=dev.voxline.ios
output=.build/ios/ui
if [[ "$action" != ios-run ]]; then
    bundle=dev.voxline.ios.preview
    case "$scene" in
        tasks|empty|detail|proofreading|settings|settings.storage|settings.appearance|settings.resolvers) ;;
        *) echo "Unknown scene: $scene" >&2; exit 1 ;;
    esac
    [[ ! -L .build && ! -L .build/ios && ! -L "$output" ]] || {
        echo "Refusing redirected preview directory: $output" >&2; exit 1;
    }
fi
device_info=$(xcrun simctl list devices available --json | python3 -c '
import json, os, sys
devices = [d for runtime, group in json.load(sys.stdin)["devices"].items()
           if ".iOS-" in runtime for d in group if d["isAvailable"]]
requested, model = sys.argv[1:]
if requested:
    selected = next((d for d in devices if d["udid"] == requested), None)
else:
    selected = next((d for d in devices if d["name"] == model and d["state"] == "Booted"), None)
    if selected is None:
        selected = next((d for d in devices if d["name"] == model), None)
    if selected is None and os.getenv("GITHUB_ACTIONS") == "true":
        selected = next((d for d in devices if d["name"].startswith("iPhone")), None)
        if selected:
            print("::notice::Using available simulator " + selected["name"], file=sys.stderr)
if selected is None:
    sys.exit(f"Missing {model} simulator. Use --list and SIMULATOR_UDID.")
print(selected["udid"], selected["state"])
' "$device_id" "$model")
read -r device_id device_state <<< "$device_info"
destination="platform=iOS Simulator,id=$device_id"
case "$action" in
    ios-run) Scripts/build-ios.sh simulator "$configuration" "$destination" ;;
    ios-ui) VOXLINE_UI_ACTION=run Scripts/build-ios.sh simulator debug "$destination" ;;
    ios-shot)
        [[ "$shot" == before || "$shot" == after ]] || exit 1
        exec swift Scripts/capture-ui.swift --platform ios --device "$device_id" --output "$output/gallery" --page "$scene-$shot" ;;
    ios-scene|ios-ui-clean|ios-test|ios-ui-test) ;;
    *) exit 1 ;;
esac
case "$configuration" in
    debug) xcode_configuration=Debug ;;
    release) xcode_configuration=Release ;;
esac
app_bundle="$PWD/.build/ios/simulator/DerivedData/Build/Products/$xcode_configuration-iphonesimulator/Voxline.app"
if [[ "$action" == ios-ui || "$action" == ios-scene ]]; then
    [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app_bundle/Info.plist")" == "$bundle" ]] || {
        echo "Run make ios-ui first." >&2; exit 1;
    }
    case "${UI_THEME:-system}" in
        system) mode=0 ;;
        light) mode=1 ;;
        dark) mode=2 ;;
        *) echo "UI_THEME must be system, light or dark" >&2; exit 1 ;;
    esac
    set -- -voxline.appearance.mode "$mode"
    case "${UI_LANGUAGE:-system}" in
        system) ;;
        en|zh-Hans) set -- "$@" -AppleLanguages "($UI_LANGUAGE)" ;;
        *) echo "UI_LANGUAGE must be system, en or zh-Hans" >&2; exit 1 ;;
    esac
    case "${UI_SIZE:-system}" in
        system) ;;
        large) set -- "$@" -UIPreferredContentSizeCategoryName UICTContentSizeCategoryXXXL ;;
        *) echo "UI_SIZE must be system or large" >&2; exit 1 ;;
    esac
else
    set --
fi
if [[ "$device_state" == Shutdown ]]; then
    xcrun simctl boot "$device_id"
fi
xcrun simctl bootstatus "$device_id" -b
if [[ "$action" != ios-run ]]; then
    apps=$(xcrun simctl listapps "$device_id")
    test_ids=(dev.voxline.ios.uitest dev.voxline.ios-uitests.uitest.xctrunner)
    case "$action" in
        ios-test|ios-ui-test) reset_ids=("${test_ids[@]}") ;;
        ios-ui-clean) reset_ids=("$bundle" "${test_ids[@]}") ;;
        *) reset_ids=("$bundle") ;;
    esac
    for id in "${reset_ids[@]}"; do
        if [[ "$apps" == *"\"$id\" ="* ]]; then
            echo "Uninstalling $id from $device_id"
            xcrun simctl uninstall "$device_id" "$id"
        fi
    done
    if [[ "$action" == ios-test || "$action" == ios-ui-test ]]; then
        if [[ "$action" == ios-ui-test ]]; then export IOS_TEST_SCOPE=ui; fi
        mkdir -p "$output"
        rm -rf "$output/Test.xcresult"
        VOXLINE_UI_ACTION=test exec Scripts/build-ios.sh simulator debug "$destination"
    fi
    if [[ "$action" == ios-ui-clean ]]; then
        if [[ "$device_state" == Shutdown ]]; then xcrun simctl shutdown "$device_id"; fi
        exec Scripts/clean.sh simulator
    fi
fi
developer_dir=$(xcode-select -p)
if [[ -d "$developer_dir/Applications/Simulator.app" ]]; then
    open -a "$developer_dir/Applications/Simulator.app" --args -CurrentDeviceUDID "$device_id"
elif [[ -d "$(dirname "$developer_dir")/Applications/DeviceHub.app" ]]; then
    open -a "$(dirname "$developer_dir")/Applications/DeviceHub.app"
else
    open -a Simulator --args -CurrentDeviceUDID "$device_id"
fi
xcrun simctl install "$device_id" "$app_bundle"
# Replacing the installed app preserves its sandbox data; launch terminates an old instance.
if [[ "$action" != ios-run ]]; then
    data=$(xcrun simctl get_app_container "$device_id" "$bundle" data)
    cp Tests/VoxlineMediaTests/Fixtures/multi-audio.mov "$data/Documents/preview.mov"
    export SIMCTL_CHILD_VOXLINE_SCENE="$scene"
fi
xcrun simctl launch --terminate-running-process "$device_id" "$bundle" "$@"
echo "已在模拟器启动 Voxline：$device_id"
