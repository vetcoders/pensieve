#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
package="$root/Pensieve/MLXService"
revision=e1478cdafb03cd8ed5461d1cf76b265cb000d87d
dependencies="$package/Dependencies"
donor="$dependencies/mlx-swift-lm"
configuration=${1:-release}

case "$configuration" in
    debug|release|resolve) ;;
    *) echo "usage: $0 [debug|release|resolve] [output .xpc]" >&2; exit 2 ;;
esac

mkdir -p "$dependencies"
# Materialize the exact donor without changing its branch. The two manifest
# substitutions bridge the published LM and audio dependency constraints.
staging=$(mktemp -d "$dependencies/.stage.XXXXXX")
trap 'rm -rf "$staging"' EXIT
if [[ ! -f "$donor/.pensieve-revision" ]] || [[ $(cat "$donor/.pensieve-revision") != "$revision" ]]; then
    git init -q "$staging/git"
    git -C "$staging/git" fetch --quiet --depth=1 https://github.com/LibraxisAI/mlx-swift-lm.git "$revision"
    test "$(git -C "$staging/git" rev-parse FETCH_HEAD)" = "$revision"
    mkdir "$staging/source"
    git -C "$staging/git" archive "$revision" | tar -xf - -C "$staging/source"
    python3 - "$staging/source/Package.swift" <<'PY'
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
manifest = path.read_text()
for old, new in [
    ('swift-huggingface.git", from: "0.9.0"', 'swift-huggingface.git", from: "1.0.1"'),
    ('swift-jinja.git", exact: "2.3.6"', 'swift-jinja.git", exact: "2.4.2"'),
]:
    if manifest.count(old) != 1:
        raise SystemExit(f"Unexpected mlx-swift-lm manifest: {old}")
    manifest = manifest.replace(old, new)
path.write_text(manifest)
PY
    printf '%s\n' "$revision" > "$staging/source/.pensieve-revision"
    if [[ -e "$donor" ]]; then
        mv "$donor" "$staging/retired"
    fi
    mv "$staging/source" "$donor"
fi

cd "$package"
if [[ "$configuration" == resolve ]]; then
    swift package resolve
    exit
fi

swift build --arch arm64 -c "$configuration" --product PensieveMLXService
swift build --arch arm64 -c "$configuration" --product PensieveMLXSmoke
bin=$(swift build --arch arm64 -c "$configuration" --show-bin-path)
mlx_revision=$(git -C .build/checkouts/mlx-swift rev-parse HEAD)
sdk_build=$(xcrun --show-sdk-build-version)
metal=".build/mlx-$mlx_revision-$sdk_build.metallib"
if [[ ! -s "$metal" && -s "$bin/mlx.metallib" ]]; then
    # The original staging location was configuration-specific.
    mv "$bin/mlx.metallib" "$metal"
fi
if [[ ! -s "$metal" ]]; then
    bash "$donor/scripts/build-metallib.sh" "$staging/mlx.metallib"
    mv "$staging/mlx.metallib" "$metal"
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
