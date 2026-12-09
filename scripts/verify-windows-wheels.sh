#!/usr/bin/env bash
# The gate publish.yml's pypi-publish job runs on dist/ right before the
# upload: it fails unless dist holds exactly one wheel each for win_amd64,
# win32 and win_arm64, no other Windows wheel and no wheel tagged any (which
# pip installs on Windows too), each Windows wheel's RECORD matches
# its contents, and each .pyd passes verify-windows-signing.sh. The rule for
# what counts as a Windows wheel lives in windows-wheel.py alone.
#
# It reads the wheels as archives and never imports or runs what they hold.
#
# Usage: scripts/verify-windows-wheels.sh <dist dir>
#
# Takes WINDOWS_EXPECTED_SUBJECT and WINDOWS_TRUST_ANCHORS as
# verify-windows-signing.sh does; WINDOWS_TRUST_ANCHORS must be an absolute
# path, because the verifier runs in a directory of its own. Needs python3
# and osslsigncode.
set -euo pipefail

if [ "$#" -ne 1 ]; then
	echo "usage: verify-windows-wheels.sh <dist dir>" >&2
	exit 2
fi

scripts=$(cd "$(dirname "$0")" && pwd)
dist=$(cd "$1" && pwd)

wheels=$(python3 -I "$scripts/windows-wheel.py" select "$dist")

work=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/verify-windows-wheels.XXXXXX")
trap 'rm -rf "$work"' EXIT

failed=0
while read -r wheel; do
	base=$(basename "$wheel")
	echo "==> $base"
	mkdir -p "$work/$base/ngrok"
	# extract checks RECORD and the members first, and names the wheel in
	# its own errors.
	if ! python3 -I "$scripts/windows-wheel.py" extract "$wheel" "$work/$base/ngrok/ngrok.pyd"; then
		failed=1
		continue
	fi
	# Run from the wheel's directory so the verifier names the .pyd by its
	# path in the wheel, and prefix each line with the wheel it is about.
	if ! (cd "$work/$base" && "$scripts/verify-windows-signing.sh" ngrok/ngrok.pyd) 2>&1 |
		awk -v prefix="$base: " '{ print prefix $0 }'; then
		failed=1
	fi
done <<<"$wheels"
exit "$failed"
