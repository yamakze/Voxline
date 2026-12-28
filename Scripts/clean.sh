#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

[[ -e .build || -L .build ]] || exit 0
# Never traverse a redirected build root or a linked parent of a cleanup target.
for path in .build .build/index-build .build/ios .build/ios/{simulator,device}{,/DerivedData}; do
    if [[ -L "$path" ]]; then
        echo "Refusing to clean through symlink: $path" >&2
        exit 1
    fi
done

echo "Before:"
du -sh .build
echo "Removing .build/ios/ui (preview gallery and UI test result)"
rm -rf .build/ios/ui
platforms=(simulator)
if [[ "${1:-}" != simulator ]]; then
    platforms+=(device)
    # Keep SwiftPM repositories, checkouts, binary artifacts and workspace state.
    for path in .build .build/index-build; do
        rm -rf "$path"/{arm64,x86_64}-apple-macosx "$path"/{debug,release,plugins} \
            "$path"/{debug,release,plugin-tools}.yaml "$path"/build.db
    done
    rm -rf .build/{localization,packaging,out}
fi
# Preserve SourcePackages so the next preview works offline.
for platform in "${platforms[@]}"; do
    path=".build/ios/$platform/DerivedData"
    echo "Removing $path build products, indexes and caches"
    rm -rf "$path"/{Build,Index.noindex,ModuleCache.noindex,CompilationCache.noindex,SDKStatCaches.noindex}
done
echo "After:"
du -sh .build
