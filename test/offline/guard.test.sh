#!/usr/bin/env bash
# The account pin (lib/aws-guard.sh): the check that stops a script from
# running against the wrong AWS account.
source "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

new_world fresh
run network/01-vpc.sh dev
succeeds "the first run pins the account"
contains "in config/dev.local.env" "$(cat "${FAKE_ROOT}/config/dev.local.env")" "AWS_ACCOUNT_ID_PINNED=111122223333"

echo "AWS_ACCOUNT_ID_PINNED=999999999999" > "${FAKE_ROOT}/config/dev.local.env"
cp "${FAKE_ROOT}/config/dev.secrets.env.example" "${FAKE_ROOT}/config/dev.secrets.env"
: > "${FAKE_DIR}/calls.log"
while IFS= read -r script; do
  ANSWERS=dev run "$script" dev
  contains "${script} refuses another account" "$OUTPUT" "does not match the account pinned"
done < <(cd "$REPO" && git ls-files -co --exclude-standard '*.sh' | grep -vE '^(lib/|test/offline|test/lint)')
equals "before anything but the identity is asked" "$(calls | grep -v 'sts get-caller-identity' || true)" ""

new_world fresh
cat > "${FAKE_DIR}/override.sh" <<'O'
override() { [[ "$CALL" == "sts get-caller-identity" ]] && exit 255; return 1; }
O
run network/01-vpc.sh dev
fails "no credentials"
contains "gives one clear message" "$OUTPUT" "AWS CLI is not authenticated"

finish
