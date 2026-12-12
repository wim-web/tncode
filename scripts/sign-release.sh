#!/bin/bash
set -euo pipefail

app=$1
signing_dir=$2
rcodesign=$3
service=dev.tncode.Keychain
nested="Contents/XPCServices/$service.xpc"
helper="$app/$nested"
certificate='certificate leaf = H"BD4A065918A7C625960338A55969126B2D57E998"'
grep -Fq "$certificate" Sources/tncode/KeychainAccess.swift || { echo "Keychain signing identity mismatch" >&2; exit 1; }
app_requirement="identifier \"dev.tncode.app\" and $certificate"
node_requirement="identifier \"dev.tncode.node\" and $certificate"
helper_requirement="identifier \"$service\" and $certificate"

# Keychain can bind permission to the self-signed service's CDHash. Keep app versions out of it.
umask 022
mkdir -p "$helper/Contents/MacOS"
cp Sources/KeychainService/Info.plist "$helper/Contents/Info.plist"
swiftc -O -whole-module-optimization -target "$(uname -m)-apple-macos14.0" -module-name TNCodeKeychain \
  Sources/tncode/KeychainAccess.swift Sources/KeychainService/main.swift -o "$helper/Contents/MacOS/tncode-keychain"
plutil -insert TNCodeKeychainService -string "$service" "$app/Contents/Info.plist"

csreq -r "=$app_requirement" -b "$signing_dir/app.req"
csreq -r "=$node_requirement" -b "$signing_dir/node.req"
csreq -r "=$helper_requirement" -b "$signing_dir/helper.req"
sign() {
  "$rcodesign" --config-file /dev/null sign --timestamp-url none --code-signature-flags runtime \
    --p12-file "$signing_dir/identity.p12" --p12-password-file "$signing_dir/password" "$@"
}
sign --code-requirements-file "$signing_dir/helper.req" "$helper"
sign --exclude "$nested" --code-requirements-file "$signing_dir/app.req" \
  --binary-identifier 'Contents/Helpers/node:dev.tncode.node' \
  --code-requirements-file "Contents/Helpers/node:$signing_dir/node.req" "$app"
codesign --verify --strict -R="$node_requirement" "$app/Contents/Helpers/node"
codesign --verify --strict -R="$helper_requirement" "$helper"
codesign --verify --deep --strict -R="$app_requirement and info[TNCodeKeychainService] = \"$service\"" "$app"
