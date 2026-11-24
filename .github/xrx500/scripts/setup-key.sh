#!/usr/bin/env bash
# Install the apk signing key from the XRX500_APK_KEY secret as
# private-key.pem and public-key.pem in <dir>, which is where the OpenWrt
# build looks for it.
#
# Usage: setup-key.sh <dir>
#
# With XRX500_THROWAWAY_KEY=true the script ignores XRX500_APK_KEY and makes a
# new key. Nothing that is published may be signed with such a key.
set -euo pipefail

dir=$1
mkdir -p "$dir"
sec=$dir/private-key.pem
pub=$dir/public-key.pem

if [ "${XRX500_THROWAWAY_KEY:-false}" = true ]; then
	echo "::warning::Signing with a throwaway key."
	(umask 077 && openssl ecparam -name prime256v1 -genkey -noout -out "$sec")
elif [ -z "${XRX500_APK_KEY:-}" ]; then
	echo "::error::The XRX500_APK_KEY secret is not set. See .github/xrx500/README.md."
	exit 1
else
	(umask 077 && printf '%s\n' "$XRX500_APK_KEY" > "$sec")
fi

if ! openssl ec -in "$sec" -check -noout >/dev/null 2>&1; then
	echo "::error::XRX500_APK_KEY is not a PEM EC private key."
	exit 1
fi
if ! openssl ec -in "$sec" -text -noout 2>/dev/null | grep -q 'prime256v1'; then
	echo "::error::XRX500_APK_KEY must be a prime256v1 (P-256) key, which is what apk expects."
	exit 1
fi

openssl ec -in "$sec" -pubout -out "$pub" 2>/dev/null
chmod 644 "$pub"
