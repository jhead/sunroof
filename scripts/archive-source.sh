#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

archive=${1:?Usage: archive-source.sh path/to/Sunroof-source.tar.gz}
mkdir -p "$(dirname "$archive")"
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
source="$scratch/Sunroof-source"
mkdir -p "$source/Vendor/moonlight-common-c" "$source/Vendor/release-sources"

git archive HEAD | tar -xf - -C "$source"
core=Vendor/moonlight-common-c
git -C "$core" archive HEAD | tar -xf - -C "$source/$core"
export source
git -C "$core" submodule foreach --quiet --recursive '
    mkdir -p "$source/Vendor/moonlight-common-c/$displaypath" &&
    git archive "$sha1" | tar -xf - -C "$source/Vendor/moonlight-common-c/$displaypath"
'
git -C "$core" rev-parse HEAD > "$source/Vendor/.moonlight-revision"
cp Vendor/release-sources/*.tar.gz "$source/Vendor/release-sources/"
git rev-parse HEAD > "$source/SOURCE_REVISION"

COPYFILE_DISABLE=1 tar -czf "$archive" -C "$scratch" Sunroof-source
