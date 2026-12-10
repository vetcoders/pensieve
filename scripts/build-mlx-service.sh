#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
package="$root/Pensieve/MLXService"
configuration=${1:-release}

case "$configuration" in
    debug|release|resolve) ;;
    *) echo "usage: $0 [debug|release|resolve] [output .xpc]" >&2; exit 2 ;;
esac

cd "$package"
if [[ "$configuration" == resolve ]]; then
    swift package resolve
    exit
fi

swift build --force-resolved-versions --arch arm64 -c "$configuration" --product PensieveMLXService
swift build --force-resolved-versions --arch arm64 -c "$configuration" --product PensieveMLXSmoke
bin=$(swift build --force-resolved-versions --arch arm64 -c "$configuration" --show-bin-path)
mlx_revision=$(git -C .build/checkouts/mlx-swift rev-parse HEAD)
sdk_build=$(xcrun --show-sdk-build-version)
metal=".build/mlx-$mlx_revision-$sdk_build.metallib"
if [[ ! -s "$metal" ]]; then
    staging=$(mktemp -d .build/.metal.XXXXXX)
    trap 'rm -rf "$staging"' EXIT
    bash .build/checkouts/mlx-swift-lm/scripts/build-metallib.sh "$staging/default.metallib"
    mv "$staging/default.metallib" "$metal"
fi

output=${2:-"$bin/PensieveMLXService.xpc"}
mkdir -p "$output/Contents/MacOS" "$output/Contents/Resources"
cp "$package/Info.plist" "$output/Contents/Info.plist"
cp "$bin/PensieveMLXService" "$output/Contents/MacOS/"
cp "$metal" "$output/Contents/Resources/default.metallib"
for bundle in "$bin"/*.bundle; do
    [[ -d "$bundle" ]] || continue
    [[ "$(basename "$bundle")" != mlx-swift_Cmlx.bundle ]] || continue
    ditto "$bundle" "$output/Contents/Resources/$(basename "$bundle")"
done
