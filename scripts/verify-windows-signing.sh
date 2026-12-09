#!/usr/bin/env bash
# Verify that each Windows native module carries exactly one Authenticode
# signature that chains to a trusted root, is timestamped, and was made by
# WINDOWS_EXPECTED_SUBJECT. verify-windows-wheels.sh runs it on the .pyd of
# each Windows wheel, so that PyPI never receives one without our
# signature. On Windows 11, Smart App
# Control's signing rules blocked the unsigned module and passed the
# EV-signed ngrok agent; this script checks only the signature, not what
# Windows decides.
#
# Adapted from ngrok-agent's scripts/verify-windows-signing.sh, keeping only
# what a bare PE needs. It never executes what it verifies.
#
# Usage: scripts/verify-windows-signing.sh <module.pyd>...
#
# WINDOWS_EXPECTED_SUBJECT is one subject component, such as
# 'CN=ngrok, Inc.', matched exactly against one component of the signer's
# subject. WINDOWS_TRUST_ANCHORS optionally names a PEM bundle to trust in
# place of the system one, for the tests.
set -euo pipefail

if [ "$#" -eq 0 ]; then
	echo "usage: verify-windows-signing.sh <module.pyd>..." >&2
	exit 2
fi

if [ -z "${WINDOWS_EXPECTED_SUBJECT:-}" ]; then
	echo "Error: WINDOWS_EXPECTED_SUBJECT is not set; any trusted certificate would pass." >&2
	exit 1
fi
# grep reads each line of a pattern as a pattern of its own, so a second line
# would admit a second signer.
if [ "$WINDOWS_EXPECTED_SUBJECT" != "${WINDOWS_EXPECTED_SUBJECT%%$'\n'*}" ]; then
	echo "Error: WINDOWS_EXPECTED_SUBJECT must be one line." >&2
	exit 1
fi

if ! command -v osslsigncode >/dev/null; then
	echo "Error: osslsigncode is not on PATH." >&2
	exit 1
fi

anchor_args=()
if [ -n "${WINDOWS_TRUST_ANCHORS:-}" ]; then
	# The timestamp chains to a TSA root, which osslsigncode takes separately.
	anchor_args=(-CAfile "$WINDOWS_TRUST_ANCHORS" -TSA-CAfile "$WINDOWS_TRUST_ANCHORS")
fi

# signer_subject prints the code-signing certificate's subject, as
# osslsigncode prints it. The first Subject after the signer heading is the
# signer's; later ones belong to the timestamp chain.
signer_subject() {
	awk '
		/^Signer.s certificate:/ { in_signer = 1 }
		in_signer && /Subject:/ {
			sub(/^[[:space:]]*Subject:[[:space:]]*/, "")
			print
			exit
		}
	' <<<"$1"
}

# subject_components prints a subject's components one per line. A comma
# inside a value is escaped (osslsigncode 2.x: CN=ngrok\, Inc.) or the
# subject is slash-separated (older releases: /CN=ngrok, Inc./O=...), so a
# bare split on commas would cut our own CN in two.
subject_components() {
	awk '{
		if (substr($0, 1, 1) == "/") { separator = "/"; i = 2 } else { separator = ","; i = 1 }
		component = ""
		for (; i <= length($0); i++) {
			c = substr($0, i, 1)
			if (c == "\\") { i++; component = component substr($0, i, 1); continue }
			if (c == separator) { print trim(component); component = ""; continue }
			component = component c
		}
		print trim(component)
	}
	function trim(s) { gsub(/^[ \t]+|[ \t]+$/, "", s); return s }' <<<"$1"
}

verify_module() {
	local module=$1 details status=0 subject

	echo "==> osslsigncode verify $module"
	# osslsigncode exits non-zero when it rejects, which is reported below.
	details=$(osslsigncode verify "${anchor_args[@]+"${anchor_args[@]}"}" -in "$module" 2>&1) || status=$?
	echo "$details"

	if [ "$status" -ne 0 ]; then
		echo "Error: $module failed Authenticode verification." >&2
		return 1
	fi

	# osslsigncode exits 0 when the first signature verifies, even if a nested
	# one fails, and counts the nested one here either way. The count is the
	# last such line: a signature's description is printed unescaped before
	# it, so it can hold a line that looks like the count.
	if [ "$(grep "^Number of verified signatures: " <<<"$details" | tail -n 1)" != "Number of verified signatures: 1" ]; then
		echo "Error: expected exactly one signature on $module." >&2
		return 1
	fi

	# Untimestamped, the signature stops verifying when the certificate
	# expires, on modules already installed; osslsigncode still calls it valid.
	# The outcome is the last such line, printed after the description.
	if [ "$(grep -E "^(Timestamp Server Signature verification: |Timestamp is not available)" <<<"$details" | tail -n 1)" != "Timestamp Server Signature verification: ok" ]; then
		echo "Error: $module carries no verified timestamp." >&2
		return 1
	fi

	subject=$(signer_subject "$details")
	if [ -z "$subject" ]; then
		echo "Error: could not read the signer's subject for $module." >&2
		return 1
	fi
	if ! subject_components "$subject" | grep -qxF -- "$WINDOWS_EXPECTED_SUBJECT"; then
		echo "Error: $module was not signed by $WINDOWS_EXPECTED_SUBJECT." >&2
		echo "Signer subject was: ${subject//\\/}" >&2
		return 1
	fi
	echo "==> $module signed by ${subject//\\/}"
}

failed=0
for module in "$@"; do
	verify_module "$module" || failed=1
done
exit "$failed"
