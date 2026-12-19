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
# Keep SwiftPM repositories, checkouts, binary artifacts and workspace state.
for path in .build .build/index-build; do
    rm -rf "$path"/{arm64,x86_64}-apple-macosx "$path"/{debug,release,plugins} \
        "$path"/{debug,release,plugin-tools}.yaml "$path"/build.db
done
rm -rf .build/{localization,packaging}
# Keep Xcode's SourcePackages and build logs for both simulator and IPA builds.
for path in .build/ios/{simulator,device}/DerivedData; do
    rm -rf "$path"/{Build,Index.noindex,ModuleCache.noindex,CompilationCache.noindex,SDKStatCaches.noindex}
done
echo "After:"
du -sh .build
