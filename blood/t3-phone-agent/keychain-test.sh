#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")"
svc="org.t3-phone.test.$(uuidgen)"
acct=fixture
/usr/bin/security add-generic-password -s "$svc" -a "$acct" -w '{"ssn":"000000000","dob_mmddyyyy":"01012000","zip":"00000","test_label":"English"}'
trap '/usr/bin/security delete-generic-password -s "$svc" -a "$acct" >/dev/null 2>&1' EXIT
report=$(.build/t3-phone-agent dry-run chexsystems --keychain-service "$svc" --keychain-account "$acct")
[[ "$report" == *freeze_confirmed* && "$report" == *"Press one for [REDACTED]."* && "$report" != *English* ]] || exit 1
echo "ok: temporary Keychain fixture"
