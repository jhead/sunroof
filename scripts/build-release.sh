#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

root=$PWD
work="$root/build/release"
archives="$root/Vendor/release-sources"
openssl=openssl-3.5.10
opus=opus-1.6.1

mkdir -p "$work" "$archives"
(
    cd "$archives"
    if [[ ! -f "$openssl.tar.gz" ]]; then
        curl --fail --location --retry 3 --output "$openssl.tar.gz.download" \
            "https://github.com/openssl/openssl/releases/download/$openssl/$openssl.tar.gz"
        mv "$openssl.tar.gz.download" "$openssl.tar.gz"
    fi
    if [[ ! -f "$opus.tar.gz" ]]; then
        curl --fail --location --retry 3 --output "$opus.tar.gz.download" \
            "https://downloads.xiph.org/releases/opus/$opus.tar.gz"
        mv "$opus.tar.gz.download" "$opus.tar.gz"
    fi
    shasum -a 256 -c <<CHECKSUMS
809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03  $openssl.tar.gz
6ffcb593207be92584df15b32466ed64bbec99109f007c82205f0194572411a1  $opus.tar.gz
CHECKSUMS
)

export MACOSX_DEPLOYMENT_TARGET=15.0
export SUNROOF_BUILD_DIR="$work/app"
export SUNROOF_OPENSSL_ROOT="$work/openssl"
export SUNROOF_OPUS_ROOT="$work/opus"
jobs=$(getconf _NPROCESSORS_ONLN)
source_dir=$(mktemp -d "$work/sources.XXXXXX")
trap 'rm -rf "$source_dir"' EXIT

tar -xzf "$archives/$openssl.tar.gz" -C "$source_dir"
tar -xzf "$archives/$opus.tar.gz" -C "$source_dir"
(
    cd "$source_dir/$openssl"
    ./Configure "darwin64-$(uname -m)-cc" no-shared no-tests \
        --prefix="$SUNROOF_OPENSSL_ROOT" --libdir=lib
    make -s -j "$jobs" build_libs
    make -s install_dev
)
cp "$source_dir/$openssl/LICENSE.txt" "$SUNROOF_OPENSSL_ROOT/LICENSE.txt"
if [[ -f "$source_dir/$openssl/NOTICE" ]]; then
    cp "$source_dir/$openssl/NOTICE" "$SUNROOF_OPENSSL_ROOT/NOTICE"
fi

cmake -S "$source_dir/$opus" -B "$source_dir/opus-build" -DCMAKE_BUILD_TYPE=Release \
    -DBUILD_SHARED_LIBS=OFF -DCMAKE_INSTALL_LIBDIR=lib
cmake --build "$source_dir/opus-build" --parallel "$jobs"
cmake --install "$source_dir/opus-build" --prefix "$SUNROOF_OPUS_ROOT"
cp "$source_dir/$opus/COPYING" "$SUNROOF_OPUS_ROOT/COPYING"

"$root/scripts/build.sh"
