#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
configuration="${1:-release}"
architecture="${2:-native}"
build_args=(-c "$configuration")
destination="$PWD/dist"

case "$architecture" in
    native)
        ;;
    x86_64)
        minimum_macos="$(plutil -extract LSMinimumSystemVersion raw -o - Info.plist)"
        build_args+=(--triple "x86_64-apple-macosx$minimum_macos")
        destination+="/intel"
        ;;
    *)
        printf 'Usage: %s [release|debug] [native|x86_64]\n' "$0" >&2
        exit 2
        ;;
esac
if [[ -n "${SDKROOT:-}" ]]; then
    build_args+=(--sdk "$SDKROOT")
fi

swift build "${build_args[@]}"
products="$(swift build "${build_args[@]}" --show-bin-path)"
app="$destination/HF Cache Manager.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
install -m 755 "$products/HFCacheManager" "$app/Contents/MacOS/HFCacheManager"
install -m 644 Info.plist "$app/Contents/Info.plist"
install -m 644 Sources/HFCacheManager/cache_tools.py "$app/Contents/Resources/cache_tools.py"
codesign --force --sign - "$app"
printf '%s\n' "$app"
