#!/usr/bin/env bash
# Authenticode-sign Windows PE files (here, the .pyd of each Windows wheel)
# in place with ngrok's DigiCert ONE (KeyLocker) certificate, timestamped by
# RFC 3161. publish.yml's sign-windows job runs it; pypi-publish then runs
# verify-windows-wheels.sh on the wheels it uploads: Smart App Control blocks
# an unsigned module that lacks cloud reputation.
#
# Adapted from ngrok-javascript's scripts/sign-windows-node.sh. It never
# skips: every input is required, because its only caller is the release.
#
# Usage: scripts/sign-windows-pe.sh <file.pyd>...
#
# Reads WINDOWS_SIGN_API_KEY, WINDOWS_SIGN_CLIENT_CERT (base64 of the .p12
# that authenticates us to KeyLocker), WINDOWS_SIGN_CLIENT_CERT_PASSWORD,
# WINDOWS_SIGN_KEY_ALIAS, and WINDOWS_SIGN_DESCRIPTION, the name Windows
# shows beside the publisher. Needs java, curl and openssl.
set -euo pipefail

if [ "$#" -eq 0 ]; then
	echo "usage: sign-windows-pe.sh <file.pyd>..." >&2
	exit 2
fi

missing=()
for name in WINDOWS_SIGN_API_KEY WINDOWS_SIGN_CLIENT_CERT \
	WINDOWS_SIGN_CLIENT_CERT_PASSWORD WINDOWS_SIGN_KEY_ALIAS \
	WINDOWS_SIGN_DESCRIPTION; do
	[ -n "${!name:-}" ] || missing+=("$name")
done
if [ "${#missing[@]}" -ne 0 ]; then
	echo "Error: missing signing inputs: ${missing[*]}" >&2
	exit 1
fi

if ! java -version >/dev/null 2>&1; then
	echo "Error: no usable java on PATH; jsign needs a JRE (8 or newer)." >&2
	exit 1
fi

umask 077
work_dir=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/sign-windows-pe.XXXXXX")
trap 'rm -rf "$work_dir"' EXIT

# Pinned by checksum because this jar is handed our signing credentials.
# Maven Central rate-limits shared CI addresses, so the GitHub release, which
# publishes the same bytes, is the second source.
jsign_version=7.5
jsign_sha256=602a51c3545a6dc4fb99bd2ea7152b26d1345916d0c93ddfbd5936cb735af91c
jar=$work_dir/jsign.jar
staged=
for url in \
	"https://repo1.maven.org/maven2/net/jsign/jsign/$jsign_version/jsign-$jsign_version.jar" \
	"https://github.com/ebourg/jsign/releases/download/$jsign_version/jsign-$jsign_version.jar"; do
	if curl --fail --location --silent --show-error --retry 5 --retry-max-time 120 \
		"$url" --output "$jar" &&
		[ "$(sha256sum "$jar" | cut -d' ' -f1)" = "$jsign_sha256" ]; then
		staged=$url
		break
	fi
	echo "$url did not serve jsign $jsign_version with the pinned checksum; trying the next source." >&2
done
if [ -z "$staged" ]; then
	echo "Error: no source served jsign $jsign_version with the pinned checksum." >&2
	exit 1
fi

# The client certificate authenticates us to KeyLocker; the code-signing key
# never leaves DigiCert. \r is stripped as well as \n: a secret pasted from
# Windows keeps CRLF.
client_cert=$work_dir/client.p12
if ! tr -d '\r\n' <<<"$WINDOWS_SIGN_CLIENT_CERT" | openssl base64 -d -A >"$client_cert" ||
	[ ! -s "$client_cert" ]; then
	echo "Error: WINDOWS_SIGN_CLIENT_CERT is not base64 of a .p12." >&2
	exit 1
fi

# Passed by name (jsign's env: indirection) so the API key stays out of the
# process list.
export NGROK_JSIGN_STOREPASS="$WINDOWS_SIGN_API_KEY|$client_cert|$WINDOWS_SIGN_CLIENT_CERT_PASSWORD"

for module in "$@"; do
	echo "==> jsign sign $module"
	# No --replace: a signature already on the module is kept and the new one
	# nested beside it, which the verifier's one-signature check then refuses.
	# --tsmode RFC3161 is explicit because jsign otherwise falls back to the
	# legacy Authenticode timestamp. --name and --url are what Windows shows
	# beside the publisher.
	java -jar "$jar" sign \
		--storetype DIGICERTONE \
		--storepass env:NGROK_JSIGN_STOREPASS \
		--alias "$WINDOWS_SIGN_KEY_ALIAS" \
		--alg SHA-256 \
		--tsaurl http://timestamp.digicert.com \
		--tsmode RFC3161 \
		--name "$WINDOWS_SIGN_DESCRIPTION" \
		--url "https://ngrok.com" \
		"$module"
done
