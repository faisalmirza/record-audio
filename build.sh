#!/usr/bin/env bash
# Build record-audio into ~/.cache/record-audio/record-audio (or $1).
set -euo pipefail
src="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
out="${1:-$HOME/.cache/record-audio/record-audio}"
ident=nl.faisalmirza.record-audio
mkdir -p "$(dirname "$out")"
tmp="$out.tmp.$$"
trap 'rm -f "$tmp"' EXIT
xcrun swiftc -O -swift-version 5 -target "$(uname -m)-apple-macos15.0" \
    -o "$tmp" "$src"/*.swift \
    -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$src/Info.plist"

# --- Stable code signature ----------------------------------------------------
# macOS keys the "Screen & System Audio Recording" grant to the designated
# requirement of the code signature. An ad-hoc signature's requirement is its
# cdhash, which changes with every build, so every rebuild lost the grant. A
# self-signed certificate gives a requirement that names the certificate, so the
# grant survives rebuilds.
#
# The identity lives in its own keychain (not the login keychain) with a fixed
# password. That password is NOT a secret: it only protects a self-signed key
# that is good for nothing but signing this local tool, and a fixed password
# lets the build run headless, without prompts. Created once per Mac.
KC="$HOME/Library/Keychains/record-audio-signing.keychain-db"
KC_PW="record-audio-local-signing"
CN="record-audio signing"
log="$(mktemp -t record-audio-sign)"

cert_hash() {
    security find-certificate -a -c "$CN" -Z "$KC" 2>/dev/null | awk '/^SHA-1 hash:/ { print $3; exit }'
}

user_keychains() {
    security list-keychains -d user | sed -e 's/^[[:space:]]*"//' -e 's/"$//'
}

ensure_identity() {
    if [ ! -f "$KC" ]; then
        # create-keychain also adds the keychain to the search list; put the list back.
        local before=()
        while IFS= read -r k; do before+=("$k"); done < <(user_keychains)
        security create-keychain -p "$KC_PW" "$KC" || return 1
        security list-keychains -d user -s "${before[@]}" || return 1
        security set-keychain-settings "$KC" || return 1 # no auto-lock
    fi
    security unlock-keychain -p "$KC_PW" "$KC" || return 1
    [ -n "$(cert_hash)" ] && return 0

    echo "record-audio: creating the local signing identity \"$CN\" (one time)" >&2
    local d
    d="$(mktemp -d)"
    cat >"$d/cert.cnf" <<EOF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $CN
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
EOF
    /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 7300 -config "$d/cert.cnf" \
        -keyout "$d/key.pem" -out "$d/cert.pem" &&
        /usr/bin/openssl pkcs12 -export -inkey "$d/key.pem" -in "$d/cert.pem" -name "$CN" \
            -out "$d/id.p12" -passout pass:record-audio &&
        security import "$d/id.p12" -k "$KC" -P record-audio -T /usr/bin/codesign &&
        security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$KC_PW" "$KC" >/dev/null
    local rc=$?
    rm -rf "$d"
    return $rc
}

# codesign finds the private key only through the keychain search list, so the
# keychain is in that list during signing only: after the existing keychains
# (login stays first), and the original list is put back afterwards.
sign_with_identity() {
    local hash
    hash="$(cert_hash)"
    [ -n "$hash" ] || return 1
    local before=()
    while IFS= read -r k; do before+=("$k"); done < <(user_keychains)
    local rc=0
    security list-keychains -d user -s "${before[@]}" "$KC" || return 1
    codesign -s "$hash" --keychain "$KC" -f --identifier "$ident" "$tmp" || rc=1
    security list-keychains -d user -s "${before[@]}" || rc=1
    # The designated requirement must name the certificate, not a cdhash.
    codesign -d -r- "$tmp" 2>&1 | grep -q 'certificate leaf = H"' || rc=1
    return $rc
}

signed=""
if ensure_identity >>"$log" 2>&1 && sign_with_identity >>"$log" 2>&1; then
    signed=1
fi
if [ -z "$signed" ]; then
    echo "record-audio: warning: stable signing failed, using an ad-hoc signature" >&2
    echo "  (the Screen & System Audio Recording grant is lost after this rebuild)" >&2
    sed 's/^/  /' "$log" >&2
    codesign -s - -f --identifier "$ident" "$tmp" >/dev/null 2>&1
fi
rm -f "$log"
mv -f "$tmp" "$out"
echo "built $out" >&2
