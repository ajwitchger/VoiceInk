#!/usr/bin/env zsh
# Local code-signing certificate. macOS ties permissions to the certificate, so signing every
# build with the same one keeps microphone and accessibility access across rebuilds.
# Usage: signing.sh setup | identity
set -uo pipefail
source "${0:A:h}/lib.sh"

# SHA-1 of each identity with our name, one per line. Pass -v to list only trusted ones.
list_identities() {
    security find-identity "$@" -p codesigning |
        awk -v name="\"$SIGNING_NAME\"" 'index($0, name) { print $2 }' | sort -u
}

identity() {
    local -a found=( ${(f)"$(list_identities -v)"} )
    case ${#found} in
        0) die "No trusted '$SIGNING_NAME' certificate. Run: just setup-signing" ;;
        1) print -r -- "$found[1]" ;;
        *) die "Several '$SIGNING_NAME' certificates exist (${(j:, :)found}). Delete all but one in Keychain Access." ;;
    esac
}

setup() {
    if [[ -n "$(list_identities -v)" ]]; then
        identity >/dev/null
        log_ok "'$SIGNING_NAME' already exists. Nothing to do."
        return 0
    fi

    local keychain="$HOME/Library/Keychains/login.keychain-db"
    work="$(mktemp -d)"
    chmod 700 "$work"

    # An untrusted match means an earlier setup stopped at the password prompt: only trust it again.
    if [[ -z "$(list_identities)" ]]; then
        cat >| "$work/cert.cnf" <<CNF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $SIGNING_NAME
[ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
CNF
        local pass="$(/usr/bin/openssl rand -hex 24)"
        # LibreSSL from macOS: Homebrew's OpenSSL 3 writes .p12 files that `security` rejects.
        /usr/bin/openssl req -x509 -newkey rsa:2048 -sha256 -nodes -days 3650 \
            -config "$work/cert.cnf" -keyout "$work/key.pem" -out "$work/cert.pem" 2>/dev/null
        /usr/bin/openssl pkcs12 -export -name "$SIGNING_NAME" -passout "pass:$pass" \
            -inkey "$work/key.pem" -in "$work/cert.pem" -out "$work/identity.p12"
        security import "$work/identity.p12" -k "$keychain" -P "$pass" -x -T /usr/bin/codesign ||
            die "Could not import the certificate into the login keychain."
    fi

    security find-certificate -c "$SIGNING_NAME" -p "$keychain" >| "$work/trust.pem"
    log_info "macOS will ask for your password to trust the certificate (code signing only, this user only)."
    security add-trusted-cert -r trustRoot -p codeSign -k "$keychain" "$work/trust.pem" ||
        die "The certificate was not trusted. Run 'just setup-signing' again to retry."
    local created
    created="$(identity)"
    log_ok "Created '$SIGNING_NAME' ($created)."
}

# Set here, not in setup(): zsh ties an EXIT trap set in a function to that function.
work=""
trap '[[ -z "$work" ]] || rm -rf "$work"' EXIT
trap 'exit 130' INT TERM HUP
case "${1:-}" in
    setup|identity) "$1" ;;
    *) die "Usage: signing.sh setup | identity" ;;
esac
