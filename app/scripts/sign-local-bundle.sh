#!/bin/sh
# Sign a staged build with the same Mac-only identity as "make app-stable".
# Keep the keychain search list unchanged outside this invocation.
set -eu
cd "$(dirname "$0")/.."
app="$1"
test -f "$app/Contents/MacOS/FreeFall Plus"
test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist")" = io.github.mailsleo.freefallplus
kc="$HOME/Library/Keychains/freefall-signing.keychain-db"
original="$(security list-keychains -d user | sed -e 's/^[[:space:]]*"//' -e 's/"[[:space:]]*$//')"
test -n "$original"
set_keychains() {
    set --
    while IFS= read -r path; do
        if [ -n "$path" ]; then set -- "$@" "$path"; fi
    done
    security list-keychains -d user -s "$@"
}
restore_search() {
    printf '%s\n' "$original" | set_keychains
}
trap restore_search EXIT
identity="$(scripts/local-identity.sh)"
printf '%s\n' "$identity" | grep -Eq '^[[:xdigit:]]{40}$'
printf '%s\n%s\n' "$original" "$kc" | awk '!seen[$0]++' | set_keychains
codesign --keychain "$kc" --sign "$identity" --force --options runtime --timestamp=none \
    --entitlements Resources/Freefall.entitlements "$app"
codesign --verify --deep --strict --verbose=1 "$app"
# Reject both accidental ad-hoc builds and a certificate that does not match this keychain.
codesign --verify -R="identifier \"io.github.mailsleo.freefallplus\" and certificate leaf = H\"$identity\"" "$app"
req="$(codesign -dr - "$app" 2>&1 | grep '^designated => ')"
printf '%s\n' "$req"
case "$req" in
    *cdhash*) echo "Refusing build-specific designated requirement" >&2; exit 1 ;;
    *certificate*|*anchor*) ;;
    *) exit 1 ;;
esac
