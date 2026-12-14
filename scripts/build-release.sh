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
jobs=$(sysctl -n hw.ncpu)

tar -xzf "$archives/$openssl.tar.gz" -C "$work"
tar -xzf "$archives/$opus.tar.gz" -C "$work"
(
    cd "$work/$openssl"
    ./Configure "darwin64-$(uname -m)-cc" no-shared no-tests \
        --prefix="$SUNROOF_OPENSSL_ROOT" --libdir=lib
    make -s -j "$jobs" install_sw
)
cp "$work/$openssl/LICENSE.txt" "$SUNROOF_OPENSSL_ROOT/LICENSE.txt"
if [[ -f "$work/$openssl/NOTICE" ]]; then
    cp "$work/$openssl/NOTICE" "$SUNROOF_OPENSSL_ROOT/NOTICE"
fi

cmake -S "$work/$opus" -B "$work/opus-build" -DCMAKE_BUILD_TYPE=Release \
    -DBUILD_SHARED_LIBS=OFF -DCMAKE_INSTALL_LIBDIR=lib
cmake --build "$work/opus-build" --parallel "$jobs"
cmake --install "$work/opus-build" --prefix "$SUNROOF_OPUS_ROOT"
cp "$work/$opus/COPYING" "$SUNROOF_OPUS_ROOT/COPYING"

"$root/scripts/build.sh"
