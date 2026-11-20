#!/bin/zsh
# Creates a self-signed code-signing identity "Omi Local Signing" in the login keychain.
# A stable identity keeps macOS permissions (Mic, Accessibility…) across rebuilds. Personal use only.
set -euo pipefail
NAME="Omi Local Signing"
if security find-identity -v -p codesigning | grep -q "$NAME"; then echo "exists"; exit 0; fi
T=$(mktemp -d)
cat > "$T/cfg" <<CFG
[req]
distinguished_name=dn
x509_extensions=ext
prompt=no
[dn]
CN=$NAME
[ext]
keyUsage=critical,digitalSignature
extendedKeyUsage=critical,codeSigning
basicConstraints=critical,CA:false
CFG
openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -keyout "$T/key.pem" -out "$T/cert.pem" -config "$T/cfg" 2>/dev/null
P=$(openssl rand -hex 12)
openssl pkcs12 -export -legacy -inkey "$T/key.pem" -in "$T/cert.pem" -name "$NAME" -out "$T/id.p12" -passout pass:$P 2>/dev/null \
  || openssl pkcs12 -export -inkey "$T/key.pem" -in "$T/cert.pem" -name "$NAME" -out "$T/id.p12" -passout pass:$P
security import "$T/id.p12" -k ~/Library/Keychains/login.keychain-db -P "$P" -T /usr/bin/codesign
rm -rf "$T"
echo "imported; trust it for code signing with: security add-trusted-cert -r trustRoot -p codeSign -k ~/Library/Keychains/login.keychain-db <cert>"
