#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

dmg=${1:?Usage: package-dmg.sh path/to/Sunroof.dmg}
: "${MACOS_CERTIFICATE:?Missing base64-encoded Developer ID PKCS#12 file}"
: "${MACOS_CERTIFICATE_PASSWORD:?Missing PKCS#12 password}"
: "${NOTARY_KEY:?Missing base64-encoded App Store Connect key}"
: "${NOTARY_KEY_ID:?Missing App Store Connect key ID}"

umask 077
scratch=$(mktemp -d)
keychain="$scratch/signing.keychain-db"
previous_keychains=()
while IFS= read -r entry; do
    entry=${entry#*\"}
    previous_keychains+=("${entry%\"}")
done < <(security list-keychains -d user)
cleanup() {
    security list-keychains -d user -s "${previous_keychains[@]}" 2>/dev/null || true
    security delete-keychain "$keychain" 2>/dev/null || true
    rm -rf "$scratch"
}
trap cleanup EXIT

keychain_password=$(openssl rand -hex 32)
printf '%s' "$MACOS_CERTIFICATE" | base64 -D > "$scratch/signing.p12"
printf '%s' "$NOTARY_KEY" | base64 -D > "$scratch/notary.p8"
security create-keychain -p "$keychain_password" "$keychain"
security list-keychains -d user -s "$keychain" "${previous_keychains[@]}"
security unlock-keychain -p "$keychain_password" "$keychain"
security import "$scratch/signing.p12" -k "$keychain" -P "$MACOS_CERTIFICATE_PASSWORD" -T /usr/bin/codesign
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$keychain_password" "$keychain" >/dev/null
identity=$(security find-identity -v -p codesigning "$keychain" | awk '/"Developer ID Application:/ { print $2; exit }')
if [[ -z "$identity" ]]; then
    echo "The PKCS#12 file must contain a Developer ID Application certificate and private key." >&2
    exit 1
fi

mkdir -p "$scratch/volume" "$(dirname "$dmg")"
chmod 755 "$scratch/volume"
app="$scratch/volume/Sunroof.app"
ditto build/release/app/Sunroof.app "$app"
codesign --force --options runtime --timestamp --keychain "$keychain" --sign "$identity" "$app"
codesign --verify --deep --strict --verbose=2 "$app"
ln -s /Applications "$scratch/volume/Applications"
hdiutil create -ov -volname Sunroof -srcfolder "$scratch/volume" -format UDZO "$dmg"
codesign --force --timestamp --keychain "$keychain" --sign "$identity" "$dmg"
codesign --verify --verbose=2 "$dmg"

notary_args=(--key "$scratch/notary.p8" --key-id "$NOTARY_KEY_ID")
if [[ -n ${NOTARY_ISSUER_ID:-} ]]; then
    notary_args+=(--issuer "$NOTARY_ISSUER_ID")
fi
result="$scratch/notary-result.json"
if ! xcrun notarytool submit "$dmg" "${notary_args[@]}" --wait --timeout 25m --output-format json > "$result" ||
    [[ $(plutil -extract status raw -o - "$result" 2>/dev/null) != Accepted ]]; then
    cat "$result"
    submission=$(plutil -extract id raw -o - "$result" 2>/dev/null || true)
    if [[ -n "$submission" ]]; then
        xcrun notarytool log "$submission" "${notary_args[@]}" || true
    fi
    exit 1
fi
cat "$result"
xcrun stapler staple "$dmg"
xcrun stapler validate "$dmg"
spctl --assess --type open --context context:primary-signature --verbose=2 "$dmg"
