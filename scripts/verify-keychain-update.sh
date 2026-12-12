#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD
rcodesign=$(command -v "${1:-rcodesign}") || { echo "Pass the path to rcodesign." >&2; exit 1; }
[[ $rcodesign = /* ]] || rcodesign="$PWD/$rcodesign"
dir=$(mktemp -d "${TMPDIR:-/tmp}/tncode-keychain.XXXXXXXX")
trap 'rm -rf "$dir"' EXIT
cd "$dir"

cat > openssl.cnf <<'EOF'
[req]
distinguished_name=dn
x509_extensions=ext
prompt=no
[dn]
CN=tncode Keychain test
[ext]
keyUsage=critical,digitalSignature
extendedKeyUsage=critical,codeSigning
EOF
/usr/bin/openssl req -config openssl.cnf -new -newkey rsa:2048 -nodes -x509 -days 1 -keyout test.key -out test.crt
printf fixture > password
/usr/bin/openssl pkcs12 -export -out identity.p12 -inkey test.key -in test.crt -passout file:password
hash=$(/usr/bin/openssl x509 -in test.crt -outform DER | shasum | cut -d' ' -f1)
mkdir -p Sources/{tncode,KeychainService}
cp "$root"/Sources/tncode/{KeyVault,KeychainClient}.swift Sources/tncode/
cp "$root/Sources/KeychainService/Info.plist" Sources/KeychainService/
for file in Sources/tncode/KeychainAccess.swift scripts/sign-release.sh; do
  mkdir -p "$(dirname "$file")"
  sed "s/BD4A065918A7C625960338A55969126B2D57E998/$hash/g" "$root/$file" > "$file"
done
cat > disable-prompts <<'SWIFT'
import Security
precondition(SecKeychainSetUserInteractionAllowed(false) == errSecSuccess)
SWIFT
cat disable-prompts "$root/Sources/KeychainService/main.swift" > Sources/KeychainService/main.swift
cat disable-prompts - > main.swift <<'SWIFT'
import Foundation
struct WorkspaceError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}
let vault = KeyVault(service: "dev.tncode.model-key")
let account = CommandLine.arguments[2]
do {
    switch CommandLine.arguments[1] {
    case "create":
        guard try !vault.exists(account) else { exit(1) }
        try vault.save("test-only", account: account)
    case "upgrade":
        guard try vault.exists(account), try vault.read(account) == "test-only" else { exit(1) }
        try vault.save("updated", account: account)
        guard try vault.read(account) == "updated" else { exit(1) }
    case "reject":
        do { _ = try vault.read(account) }
        catch let error as NSError where error.domain == NSCocoaErrorDomain { exit(0) }
        exit(1)
    case "remove":
        try vault.remove(account)
        guard try !vault.exists(account), try vault.read(account) == nil else { exit(1) }
    default: exit(1)
    }
} catch { print(error); exit(1) }
SWIFT
swiftc main.swift Sources/tncode/*.swift -o Probe
for version in 1 2; do
  app="build-$version.app"
  mkdir -p "$app/Contents/"{MacOS,Helpers}
  cp Probe "$app/Contents/MacOS/Probe"
  cp Probe "$app/Contents/Helpers/node"
  cat > "$app/Contents/Info.plist" <<PLIST
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>dev.tncode.app</string>
  <key>CFBundleExecutable</key><string>Probe</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSBackgroundOnly</key><true/>
  <key>CFBundleVersion</key><string>$version</string>
</dict></plist>
PLIST
  bash scripts/sign-release.sh "$app" "$dir" "$rcodesign"
done

account="test-$(uuidgen)"
first=build-1.app/Contents/MacOS/Probe
second=build-2.app/Contents/MacOS/Probe
"$first" create "$account"
trap '"$first" remove "$account"; rm -rf "$dir"' EXIT
"$second" upgrade "$account"
cp -R build-2.app changed-helper.app
codesign --force --sign - changed-helper.app/Contents/XPCServices/dev.tncode.Keychain.xpc
changed-helper.app/Contents/MacOS/Probe reject "$account"
codesign --force --sign - build-2.app
"$second" reject "$account"
"$first" remove "$account"
trap 'rm -rf "$dir"' EXIT
echo "PASS Keychain access survived the update. Both peers rejected an untrusted signature."
