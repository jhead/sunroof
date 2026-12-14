#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
revision=b4ee1cea3d19e13c0b37c26585e6b1ee174effcb
core=Vendor/moonlight-common-c
if [[ -f Vendor/.moonlight-revision ]]; then
    if [[ $(cat Vendor/.moonlight-revision) != "$revision" ]]; then
        echo "Expected moonlight-common-c revision $revision in the source archive" >&2
        exit 1
    fi
else
    if [[ ! -d "$core/.git" ]]; then
        git clone --no-checkout https://github.com/moonlight-stream/moonlight-common-c.git "$core"
        git -C "$core" checkout --detach "$revision"
    fi
    if [[ "$(git -C "$core" rev-parse HEAD)" != "$revision" ]]; then
        echo "Expected moonlight-common-c revision $revision in $core" >&2
        exit 1
    fi
    git -C "$core" submodule update --init --recursive
fi
build_dir=${SUNROOF_BUILD_DIR:-build}
openssl_root=${SUNROOF_OPENSSL_ROOT:-$(brew --prefix openssl@3)}
opus_root=${SUNROOF_OPUS_ROOT:-$(brew --prefix opus)}
deployment_target=${MACOSX_DEPLOYMENT_TARGET:-$(sw_vers -productVersion | cut -d. -f1).0}
cmake -S . -B "$build_dir" -DCMAKE_OSX_DEPLOYMENT_TARGET="$deployment_target" \
    -DCMAKE_BUILD_TYPE=Release -DOPENSSL_ROOT_DIR="$openssl_root" -DOPUS_ROOT="$opus_root"
cmake --build "$build_dir" --parallel
app="$build_dir/Sunroof.app"
licenses="$app/Contents/Resources/Licenses"
mkdir -p "$licenses"
cp LICENSE "$licenses/Sunroof-GPL-3.0.txt"
cp NOTICE "$licenses/NOTICE.txt"
cp "$core/LICENSE.txt" "$licenses/Moonlight.txt"
cp "$core/enet/LICENSE" "$licenses/ENet.txt"
cp "$core/nanors/LICENSE" "$licenses/nanors.txt"
cp "$opus_root/COPYING" "$licenses/Opus.txt"
cp "$openssl_root/LICENSE.txt" "$licenses/OpenSSL.txt"
if [[ -f "$openssl_root/NOTICE" ]]; then
    cp "$openssl_root/NOTICE" "$licenses/OpenSSL-NOTICE.txt"
fi
codesign --force --sign - --identifier local.sunroof.desktop "$app"
