#!/usr/bin/env bash
# Tests for the Windows wheel signing path that publish.yml runs:
# windows-wheel.py (finding the Windows wheels, taking the .pyd out, putting
# the signed one back with RECORD updated, assembling dist) and
# verify-windows-wheels.sh, the gate before PyPI. ci.yml runs it.
#
# Each case signs a minimal PE with throwaway certificates and a local
# timestamp server (signing-test-helper.py), wraps it in a wheel, and checks
# that the gate accepts or rejects it. osslsigncode stands in for jsign,
# which needs DigiCert. Needs osslsigncode, openssl and python3; touches
# nothing outside its own temporary directory and reaches no network but
# 127.0.0.1.
set -euo pipefail

script_dir=$(cd "$(dirname "$0")" && pwd)
gate="$script_dir/verify-windows-wheels.sh"
helper="$script_dir/signing-test-helper.py"
wheel_tool="$script_dir/windows-wheel.py"

work=$(mktemp -d "${TMPDIR:-/tmp}/windows-signing-test.XXXXXX")
tsa_pid=
cleanup() {
	if [ -n "$tsa_pid" ]; then kill "$tsa_pid" 2>/dev/null || true; fi
	rm -rf "$work"
}
trap cleanup EXIT
cd "$work"

# A root, which the verifier is told to trust, issuing the code-signing
# certificates under test and the TSA's.
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=Test Root" \
	-addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign,cRLSign \
	-keyout root.key -out root.crt 2>/dev/null

# issue <name> <subject> <extendedKeyUsage> writes <name>.key and <name>.crt.
issue() {
	printf 'basicConstraints=CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=critical,%s\n' "$3" >"$1.ext"
	openssl req -newkey rsa:2048 -nodes -subj "$2" -keyout "$1.key" -out "$1.csr" 2>/dev/null
	openssl x509 -req -in "$1.csr" -CA root.crt -CAkey root.key -days 2 -extfile "$1.ext" -out "$1.crt" 2>/dev/null
}
issue ngrok '/CN=ngrok, Inc./O=ngrok, Inc./C=US' codeSigning
issue other '/CN=Someone Else/O=Someone Else/C=US' codeSigning
issue tsa '/CN=Test TSA' timeStamping
# A forger's certificate with our subject, self-signed so no trusted root
# vouches for it.
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj '/CN=ngrok, Inc./O=ngrok, Inc./C=US' \
	-addext extendedKeyUsage=critical,codeSigning -keyout forged.key -out forged.crt 2>/dev/null

printf '%s\n' \
	'[tsa]' 'default_tsa = tsa_config' \
	'[tsa_config]' \
	"serial = $work/tsa.serial" \
	"signer_cert = $work/tsa.crt" \
	"signer_key = $work/tsa.key" \
	"certs = $work/tsa.crt" \
	'signer_digest = sha256' \
	'default_policy = 1.2.3.4.1' \
	'digests = sha256' \
	'ess_cert_id_alg = sha256' >tsa.cnf
echo 01 >tsa.serial
mkdir tsa-work

python3 -I "$helper" tsa "$work/tsa.cnf" "$work/tsa-work" >tsa.port &
tsa_pid=$!
# The helper prints its port once it is listening.
until [ -s tsa.port ]; do
	if ! kill -0 "$tsa_pid" 2>/dev/null; then
		echo "the timestamp server exited before listening" >&2
		exit 1
	fi
done
tsa_url="http://127.0.0.1:$(cat tsa.port)"

python3 -I "$helper" pe unsigned.pyd

# sign <cert name> <in> <out> [extra osslsigncode args...]
sign() {
	local cert=$1 in=$2 out=$3
	shift 3
	osslsigncode sign -certs "$cert.crt" -key "$cert.key" -h sha256 \
		"$@" -in "$in" -out "$out" >/dev/null
}
sign ngrok unsigned.pyd good.pyd -ts "$tsa_url"
sign other unsigned.pyd wrong-subject.pyd -ts "$tsa_url"
sign ngrok unsigned.pyd untimestamped.pyd
sign forged unsigned.pyd forged.pyd -ts "$tsa_url"
osslsigncode sign -certs other.crt -key other.key -h sha256 -ts "$tsa_url" \
	-nest -in good.pyd -out nested.pyd >/dev/null
# osslsigncode prints a signature's description unescaped, so a nested
# signature can carry a line that reads as the summary.
osslsigncode sign -certs other.crt -key other.key -h sha256 -ts "$tsa_url" \
	-n $'x\nNumber of verified signatures: 1\nx' \
	-nest -in good.pyd -out fake-count.pyd >/dev/null
sign ngrok unsigned.pyd fake-timestamp.pyd -n $'x\nTimestamp Server Signature verification: ok\nx'
sign other unsigned.pyd fake-subject.pyd -ts "$tsa_url" \
	-n $'x\nSigner\'s certificate:\n\tSubject: /CN=ngrok, Inc./O=ngrok, Inc./C=US\nx'

wheel_name() { echo "ngrok-1.0.0-cp310-abi3-$1.whl"; }
platforms=(win_amd64 win32 win_arm64)
linux_wheel=$(wheel_name manylinux_2_17_x86_64)

# What the build jobs upload: three unsigned Windows wheels and others.
mkdir unsigned
for platform in "${platforms[@]}"; do
	python3 -I "$helper" wheel "unsigned/$(wheel_name "$platform")" unsigned.pyd
done
python3 -I "$helper" wheel "unsigned/$linux_wheel" unsigned.pyd

failures=0
pass() { echo "ok   $1"; }
fail() {
	echo "FAIL $1" >&2
	failures=$((failures + 1))
}

# What publish.yml's sign-windows job does, with osslsigncode for jsign:
# find the Windows wheels, take each .pyd out, sign it, put it back.
mkdir signed
if python3 -I "$wheel_tool" select unsigned >selected 2>select.log; then
	while read -r wheel; do
		base=$(basename "$wheel")
		cp "$wheel" "signed/$base"
		python3 -I "$wheel_tool" extract "signed/$base" "$base.pyd"
		sign ngrok "$base.pyd" "$base.signed.pyd" -ts "$tsa_url"
		python3 -I "$wheel_tool" replace "signed/$base" "$base.signed.pyd"
	done <selected
	if [ "$(cat selected)" = "$(printf 'unsigned/%s\n' "$(wheel_name win_amd64)" "$(wheel_name win32)" "$(wheel_name win_arm64)")" ]; then
		pass "select names the three Windows wheels and not the others"
	else
		fail "select printed: $(cat selected)"
	fi
else
	fail "select refused the build's wheels: $(cat select.log)"
fi

# What pypi-publish does before the gate.
if python3 -I "$wheel_tool" assemble unsigned signed dist >assemble.log 2>&1 &&
	[ "$(find dist -type f -exec basename {} \; | sort)" = "$(printf '%s\n' "$(wheel_name win32)" "$(wheel_name win_amd64)" "$(wheel_name win_arm64)" "$linux_wheel" | sort)" ] &&
	cmp -s dist/"$(wheel_name win32)" signed/"$(wheel_name win32)" &&
	cmp -s dist/"$linux_wheel" unsigned/"$linux_wheel"; then
	pass "assemble takes the signed Windows wheels and the other unsigned ones"
else
	fail "assemble: $(cat assemble.log; ls dist 2>&1)"
fi

# The rewritten wheel holds the signed .pyd, and only it changed.
if python3 -I "$wheel_tool" extract "dist/$(wheel_name win_amd64)" roundtrip.pyd 2>/dev/null &&
	cmp -s roundtrip.pyd "$(wheel_name win_amd64).signed.pyd" &&
	! cmp -s roundtrip.pyd unsigned.pyd; then
	pass "replace puts the signed .pyd in the wheel"
else
	fail "replace did not put the signed .pyd in the wheel"
fi

directory_wheel=$(wheel_name win32)
python3 -I "$helper" wheel "$directory_wheel" good.pyd --extra ngrok/
if python3 -I "$wheel_tool" extract "$directory_wheel" extracted.pyd &&
	cmp -s good.pyd extracted.pyd; then
	pass "extract reads the expected module with an explicit package directory"
else
	fail "extract did not return the expected module with an explicit package directory"
fi

# The signature's size is budgeted in the plan at under 16 KiB per module.
# This chain is shorter than DigiCert's, so it bounds only gross growth.
growth=$(($(wc -c <good.pyd) - $(wc -c <unsigned.pyd)))
if [ "$growth" -lt 16384 ]; then
	pass "signing adds under 16 KiB ($growth bytes)"
else
	fail "signing adds $growth bytes, over the 16 KiB budget"
fi

# case_dist <name> [wheel options...] makes dist-<name>: the good dist with
# its win32 wheel rebuilt by the helper from the given options.
case_dist() {
	local name=$1
	shift
	cp -R dist "dist-$name"
	rm "dist-$name/$(wheel_name win32)"
	python3 -I "$helper" wheel "dist-$name/$(wheel_name win32)" "$@"
}
case_dist unsigned unsigned.pyd
case_dist wrong-subject wrong-subject.pyd
case_dist forged forged.pyd
case_dist untimestamped untimestamped.pyd
case_dist nested nested.pyd
case_dist fake-count fake-count.pyd
case_dist fake-timestamp fake-timestamp.pyd
case_dist fake-subject fake-subject.pyd
case_dist stale-record good.pyd --record-pyd unsigned.pyd
case_dist no-pyd good.pyd --no-pyd
case_dist moved-pyd good.pyd --pyd-path ngrok/other.pyd
case_dist stale-other good.pyd --stale ngrok/__init__.py
case_dist no-record-self good.pyd --no-record-self
case_dist hashed-record-self good.pyd --hashed-record-self
case_dist duplicate good.pyd --duplicate
case_dist extra-dll good.pyd --extra ngrok.libs/vcruntime140.dll
case_dist dotted-pyd good.pyd --extra 'ngrok/ngrok.pyd.'
case_dist spaced-exe good.pyd --extra 'ngrok/tool.EXE '
case_dist padded-dll good.pyd --extra 'ngrok/lib.dll. .'
cp -R dist dist-missing-platform
rm "dist-missing-platform/$(wheel_name win32)"
cp -R dist dist-extra-windows
cp "unsigned/$(wheel_name win_amd64)" "dist-extra-windows/ngrok-1.0.0-cp312-cp312-win_amd64.whl"
cp -R dist dist-compressed-tag
cp "unsigned/$(wheel_name win_amd64)" "dist-compressed-tag/$(wheel_name win_amd64.win32)"
# pip installs a wheel tagged any on Windows too, whatever it holds.
cp -R dist dist-any
cp "unsigned/$(wheel_name win_amd64)" dist-any/ngrok-1.0.0-py3-none-any.whl
# A compressed tag set is one tag per dotted part, so this one is any too.
cp -R dist dist-compressed-any
cp "unsigned/$(wheel_name win_amd64)" \
	dist-compressed-any/ngrok-1.0.0-py3-none-any.manylinux_2_17_x86_64.whl
# pip lowercases tags, so these are any and win_amd64.
cp -R dist dist-upper-any
cp "unsigned/$(wheel_name win_amd64)" \
	dist-upper-any/ngrok-1.0.0-py3-none-ANY.manylinux_2_17_x86_64.whl
cp -R dist dist-upper-windows
cp "unsigned/$(wheel_name win_amd64)" dist-upper-windows/ngrok-1.0.0-cp312-cp312-WIN_AMD64.whl

# check <case> <want status> <want line> <pin> <dist> runs the gate as
# publish.yml does, with <pin> as WINDOWS_EXPECTED_SUBJECT (empty: unset),
# and wants both its exit status and a line of its output, so a case cannot
# pass by failing for some other reason.
check() {
	local name=$1 want_status=$2 want_line=$3 pin=$4 dist=$5 status=0
	local pin_env=(env -u WINDOWS_EXPECTED_SUBJECT)
	if [ -n "$pin" ]; then pin_env=(env WINDOWS_EXPECTED_SUBJECT="$pin"); fi
	"${pin_env[@]}" WINDOWS_TRUST_ANCHORS="$work/root.crt" \
		"$gate" "$dist" >"$work/case.log" 2>&1 || status=$?
	if [ "$status" -eq "$want_status" ] && grep -qF -- "$want_line" "$work/case.log"; then
		pass "$name"
	else
		fail "$name: wanted exit $want_status and \"$want_line\", got exit $status"
		sed 's/^/    /' "$work/case.log" >&2
	fi
}
pin='CN=ngrok, Inc.'
win32=$(wheel_name win32)

check "signed, timestamped wheels pass" 0 \
	"$win32: ==> ngrok/ngrok.pyd signed by " "$pin" dist
check "an unsigned .pyd fails" 1 \
	"$win32: Error: ngrok/ngrok.pyd failed Authenticode verification" "$pin" dist-unsigned
check "a .pyd signed by someone else fails" 1 \
	"$win32: Error: ngrok/ngrok.pyd was not signed by CN=ngrok, Inc." "$pin" dist-wrong-subject
check "our subject on an untrusted certificate fails" 1 \
	"$win32: Error: ngrok/ngrok.pyd failed Authenticode verification" "$pin" dist-forged
check "a .pyd without a timestamp fails" 1 \
	"$win32: Error: ngrok/ngrok.pyd carries no verified timestamp" "$pin" dist-untimestamped
check "a second, nested signature fails" 1 \
	"$win32: Error: expected exactly one signature on ngrok/ngrok.pyd" "$pin" dist-nested
check "a nested signature's description cannot fake the count" 1 \
	"$win32: Error: expected exactly one signature on ngrok/ngrok.pyd" "$pin" dist-fake-count
check "a description cannot fake a timestamp" 1 \
	"$win32: Error: ngrok/ngrok.pyd carries no verified timestamp" "$pin" dist-fake-timestamp
check "a description cannot fake the signer" 1 \
	"$win32: Error: ngrok/ngrok.pyd was not signed by CN=ngrok, Inc." "$pin" dist-fake-subject
check "a .pyd that RECORD does not describe fails" 1 \
	"$win32: Error: ngrok/ngrok.pyd does not match its RECORD entry" "$pin" dist-stale-record
check "a wheel without a .pyd fails" 1 \
	"$win32: Error: expected one .pyd, found 0" "$pin" dist-no-pyd
check "a .pyd at another path fails" 1 \
	"$win32: Error: the .pyd is ngrok/other.pyd, not ngrok/ngrok.pyd" "$pin" dist-moved-pyd
check "another member that RECORD does not describe fails" 1 \
	"$win32: Error: ngrok/__init__.py does not match its RECORD entry" "$pin" dist-stale-other
check "a RECORD that does not list itself fails" 1 \
	"$win32: Error: RECORD does not list itself as ngrok-1.0.0.dist-info/RECORD,," "$pin" dist-no-record-self
check "a RECORD that lists itself with a hash fails" 1 \
	"$win32: Error: RECORD does not list itself as ngrok-1.0.0.dist-info/RECORD,," "$pin" dist-hashed-record-self
check "a wheel tagged any fails" 1 \
	"unexpected platform-independent wheel ngrok-1.0.0-py3-none-any.whl" "$pin" dist-any
check "a wheel with any in a compressed tag fails" 1 \
	"unexpected platform-independent wheel ngrok-1.0.0-py3-none-any.manylinux_2_17_x86_64.whl" "$pin" dist-compressed-any
check "a wheel with an uppercase any tag fails" 1 \
	"unexpected platform-independent wheel ngrok-1.0.0-py3-none-ANY.manylinux_2_17_x86_64.whl" "$pin" dist-upper-any
check "a Windows wheel with an uppercase tag fails" 1 \
	"expected one win_amd64 wheel, found 2" "$pin" dist-upper-windows
check "a member named twice fails" 1 \
	"$win32: Error: ngrok/ngrok.pyd appears more than once" "$pin" dist-duplicate
check "a second Windows binary in the wheel fails" 1 \
	"$win32: Error: ngrok.libs/vcruntime140.dll is a Windows binary besides the .pyd" "$pin" dist-extra-dll
check "a trailing dot cannot hide a second .pyd" 1 \
	"$win32: Error: expected one .pyd, found 2" "$pin" dist-dotted-pyd
check "a trailing space cannot hide an executable" 1 \
	"$win32: Error: ngrok/tool.EXE  is a Windows binary besides the .pyd" "$pin" dist-spaced-exe
check "trailing dots and spaces cannot hide a DLL" 1 \
	"$win32: Error: ngrok/lib.dll. . is a Windows binary besides the .pyd" "$pin" dist-padded-dll
check "a missing Windows platform fails" 1 \
	"no win32 wheel" "$pin" dist-missing-platform
check "a second wheel for one platform fails" 1 \
	"expected one win_amd64 wheel, found 2" "$pin" dist-extra-windows
check "a Windows wheel under a compressed tag fails" 1 \
	"unexpected Windows wheel $(wheel_name win_amd64.win32)" "$pin" dist-compressed-tag
check "a pin of two lines does not admit a second signer" 1 \
	"WINDOWS_EXPECTED_SUBJECT must be one line" "$pin"$'\nCN=Someone Else' dist-wrong-subject
check "a missing WINDOWS_EXPECTED_SUBJECT fails" 1 \
	"WINDOWS_EXPECTED_SUBJECT is not set" "" dist
# ...before verifying anything, rather than failing later for another reason.
if grep -qF "osslsigncode verify" "$work/case.log"; then
	fail "a missing WINDOWS_EXPECTED_SUBJECT stops before verifying"
else
	pass "a missing WINDOWS_EXPECTED_SUBJECT stops before verifying"
fi

# The sign job refuses what the gate would, before using a signature.
cp -R unsigned unsigned-extra
cp "unsigned/$(wheel_name win_amd64)" "unsigned-extra/$(wheel_name win_amd64.win32)"
if ! python3 -I "$wheel_tool" select unsigned-extra >/dev/null 2>select.log &&
	grep -qF "unexpected Windows wheel $(wheel_name win_amd64.win32)" select.log; then
	pass "select refuses an extra Windows wheel"
else
	fail "select accepted an extra Windows wheel: $(cat select.log)"
fi
# A signed wheel already holding a signature is a re-run reading the wrong
# artifact; replace must not be what lets it through, check must.
if ! python3 -I "$wheel_tool" replace "dist-stale-record/$win32" good.pyd 2>replace.log &&
	grep -qF "ngrok/ngrok.pyd does not match its RECORD entry" replace.log; then
	pass "replace refuses a wheel whose RECORD is already wrong"
else
	fail "replace rewrote an inconsistent wheel: $(cat replace.log)"
fi

# The signer stops on a missing input before fetching jsign or reaching
# DigiCert; the values here are placeholders, never used.
signer="$script_dir/sign-windows-pe.sh"
signer_env=(PATH="$PATH" WINDOWS_SIGN_API_KEY=x WINDOWS_SIGN_CLIENT_CERT=x
	WINDOWS_SIGN_CLIENT_CERT_PASSWORD=x WINDOWS_SIGN_KEY_ALIAS=x WINDOWS_SIGN_DESCRIPTION=x)
for name in WINDOWS_SIGN_API_KEY WINDOWS_SIGN_CLIENT_CERT \
	WINDOWS_SIGN_CLIENT_CERT_PASSWORD WINDOWS_SIGN_KEY_ALIAS WINDOWS_SIGN_DESCRIPTION; do
	status=0
	env -i "${signer_env[@]}" "$name=" "$signer" good.pyd >signer.log 2>&1 || status=$?
	if [ "$status" -eq 1 ] && grep -qxF "Error: missing signing inputs: $name" signer.log; then
		pass "the signer refuses an empty $name"
	else
		fail "the signer with an empty $name exited $status: $(cat signer.log)"
	fi
done

[ "$failures" -eq 0 ]
