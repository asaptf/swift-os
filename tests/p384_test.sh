#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Independent OpenSSL fixtures, including SHA-384 padding boundaries.
set -euo pipefail
cd "$(dirname "$0")/.."
OPENSSL="${OPENSSL:-openssl}"
if [[ "$($OPENSSL version)" == LibreSSL* && -x /opt/homebrew/opt/openssl@3/bin/openssl ]]; then
    OPENSSL=/opt/homebrew/opt/openssl@3/bin/openssl
fi
W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT
python3 - "$W" "$OPENSSL" <<'PY'
import subprocess, sys
from pathlib import Path
root = Path(sys.argv[1])
for i, n in enumerate([0, 1, 3, 111, 112, 127, 128, 129, 1000]):
    p = str(root / f'case-{i}')
    Path(p + '.msg').write_bytes(bytes((j * 17 + 3) % 256 for j in range(n)))
    for cmd in [['ecparam', '-name', 'secp384r1', '-genkey', '-noout', '-out', p + '.key'],
                ['pkey', '-in', p + '.key', '-pubout', '-outform', 'DER', '-out', p + '.pub'],
                ['dgst', '-sha384', '-sign', p + '.key', '-out', p + '.sig', p + '.msg'],
                ['dgst', '-sha384', '-binary', '-out', p + '.hash', p + '.msg']]:
        subprocess.run([sys.argv[2]] + cmd, check=True, capture_output=True)
PY
"$OPENSSL" req -x509 -newkey ec -pkeyopt ec_paramgen_curve:secp384r1 -nodes -sha384 -days 1 \
 -subj /CN=TestRoot -addext basicConstraints=critical,CA:TRUE \
 -keyout "$W/root.key" -out "$W/root.pem" >/dev/null 2>&1
"$OPENSSL" req -new -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
 -subj /CN=acme-v02.api.letsencrypt.org -addext subjectAltName=DNS:acme-v02.api.letsencrypt.org \
 -keyout "$W/leaf.key" -out "$W/leaf.csr" >/dev/null 2>&1
"$OPENSSL" x509 -req -in "$W/leaf.csr" -CA "$W/root.pem" -CAkey "$W/root.key" -set_serial 1 \
 -days 1 -sha384 -copy_extensions copyall -out "$W/live-chain.pem" >/dev/null 2>&1
"${HOST_SWIFTC:-/usr/bin/swiftc}" -O tests/p384_test.swift kernel/crypto/p384.swift kernel/crypto/sha384.swift \
 kernel/crypto/p256.swift kernel/crypto/sha256.swift userland/lib/asn1.swift userland/lib/jose.swift \
 userland/lib/x509.swift userland/lib/x509_verify.swift userland/lib/rsa.swift -o "$W/test"
"$W/test" "$W" "$W/root.pem"
