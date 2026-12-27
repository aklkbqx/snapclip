#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

version=$(sed -n 's/.*static let current = "\([^"]*\)".*/\1/p' Sources/SnapClipCLI/SnapClipCLI.swift)
[ -n "$version" ] || { echo "Cannot determine version from SnapClipCLI.swift" >&2; exit 1; }

out="dist/packages/$version"
mkdir -p "$out"

swift build -c release --scratch-path .build-universal --arch arm64 --arch x86_64
bin_path="$(swift build -c release --scratch-path .build-universal --arch arm64 --arch x86_64 --show-bin-path)/snapclip"
mkdir -p dist
cp "$bin_path" dist/snapclip
chmod 755 dist/snapclip
# Debug entries hold the build machine's paths. Strip before signing, or the signature breaks.
strip -S dist/snapclip
codesign --force --sign - --identifier com.aklkbqx.snapclip dist/snapclip

tarball="snapclip_${version}_darwin_universal.tar.gz"
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
cp dist/snapclip "$stage/snapclip"
cp LICENSE "$stage/LICENSE"
cp README.md "$stage/README.md"
tar -C "$stage" --uid 0 --gid 0 --uname root --gname wheel -czf "$out/$tarball" snapclip LICENSE README.md

# Never publish an archive that names the account or folders it was built in.
gunzip -c "$out/$tarball" > "$stage/archive.tar"
for private in "$(id -un)" "$HOME" "$(pwd -P)"; do
    if LC_ALL=C grep -aqF -- "$private" "$stage/archive.tar"; then
        rm -f "$out/$tarball"
        echo "Archive contains build-machine details (user name, home or repo path); not packaged." >&2
        exit 1
    fi
done

sha256=$(shasum -a 256 "$out/$tarball" | awk '{print $1}')
(
    cd "$out"
    shasum -a 256 "$tarball" > SHA256SUMS
)

sh scripts/update-homebrew-tap.sh "$version" "$out"

echo "Packaged: $out/$tarball"
echo "Binary:   $(lipo -archs dist/snapclip)"
echo "Checksum: $sha256"
echo "Formula:  $out/snapclip.rb"

make build >/dev/null
