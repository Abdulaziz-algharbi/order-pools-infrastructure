#!/usr/bin/env bash
# billing/01-billing-alerts.sh: the budget and the cost anomaly alert.
source "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"
SCRIPT=billing/01-billing-alerts.sh

new_world fresh
ANSWERS=owner@example.com run $SCRIPT dev
succeeds "the first run"
all_answered "the first run"
matches_snapshot billing-fresh
contains "keeps the address out of git" "$(cat "${FAKE_ROOT}/config/dev.local.env")" "BILLING_ALERT_EMAIL=owner@example.com"
contains "next to the account pin" "$(cat "${FAKE_ROOT}/config/dev.local.env")" "AWS_ACCOUNT_ID_PINNED=111122223333"

: > "${FAKE_DIR}/calls.log"
export FAKE_MODE=existing
ANSWERS="" run $SCRIPT dev
succeeds "the next run doesn't ask again"
all_answered "the next run"
matches_snapshot billing-existing
equals "and creates no second budget" "$(calls | grep -cE 'create-(budget|anomaly)')" "0"

new_world fresh
ANSWERS='not an address' run $SCRIPT dev
fails "something that isn't an address is refused"
lacks "and not saved" "$(cat "${FAKE_ROOT}/config/dev.local.env")" "BILLING_ALERT_EMAIL"
equals "and nothing is created" "$(calls | grep -c 'budgets\|ce ')" "0"

new_world fresh
printf 'AWS_ACCOUNT_ID_PINNED=111122223333' > "${FAKE_ROOT}/config/dev.local.env"
ANSWERS=owner@example.com run $SCRIPT dev
succeeds "a pin file without a last line break"
contains "keeps its pin" "$(cat "${FAKE_ROOT}/config/dev.local.env")" $'111122223333\nBILLING_ALERT_EMAIL='

new_world fresh
printf 'AWS_ACCOUNT_ID_PINNED=111122223333\nBILLING_ALERT_EMAIL=oops\n' > "${FAKE_ROOT}/config/dev.local.env"
run $SCRIPT dev
fails "a saved address that's wrong is refused too"

new_world fresh
sed -i.bak 's/^ANOMALY_MIN_USD=.*/ANOMALY_MIN_USD=""/' "${FAKE_ROOT}/config/common.env"
ANSWERS=owner@example.com run $SCRIPT dev
fails "so is a missing anomaly amount"

# The CLI's text output says "None" for an account with no budgets at all.
new_world fresh
echo 'override() { [[ "$CALL" == "budgets describe-budgets" ]] && echo None; }' > "${FAKE_DIR}/override.sh"
ANSWERS=owner@example.com run $SCRIPT dev
contains "\"None\" means no budget yet" "$(calls)" "create-budget"

# A failed lookup must stop the script, not look like "nothing there".
for lookup in "ce get-anomaly-subscriptions" "budgets describe-notifications-for-budget"; do
  new_world existing
  echo "override() { [[ \"\$CALL\" == \"${lookup}\" ]] && exit 254; return 1; }" > "${FAKE_DIR}/override.sh"
  ANSWERS=owner@example.com run $SCRIPT dev
  fails "a failed '${lookup}' stops it"
done

new_world existing
echo 'override() { [[ "$CALL" == "budgets create-notification" ]] && exit 254; return 1; }' > "${FAKE_DIR}/override.sh"
ANSWERS=owner@example.com run $SCRIPT dev
fails "alerts that couldn't be put back"
contains "are reported, with what to do" "$OUTPUT" "Re-run this script"

new_world fresh
sed -i.bak 's/^BUDGET_MONTHLY_USD=.*/BUDGET_MONTHLY_USD="$30"/' "${FAKE_ROOT}/config/common.env"
ANSWERS=owner@example.com run $SCRIPT dev
fails "an amount that isn't a number is refused"

# "No permission" must not be taken for "no budget yet".
new_world fresh
echo 'override() { [[ "$CALL" == "budgets describe-budgets" ]] && exit 254; return 1; }' > "${FAKE_DIR}/override.sh"
ANSWERS=owner@example.com run $SCRIPT dev
fails "without permission to read budgets it stops"
contains "and says what to turn on" "$OUTPUT" "access to Billing information"
lacks "and creates nothing" "$(calls)" "create-budget"

new_world fresh
echo 'override() { [[ "$CALL" == "ce get-anomaly-monitors" ]] && exit 254; return 1; }' > "${FAKE_DIR}/override.sh"
ANSWERS=owner@example.com run $SCRIPT dev
fails "without Cost Explorer it stops too"
contains "but the budget is already on" "$(calls)" "create-budget"
contains "and it says so" "$OUTPUT" "The budget above is ready"

finish
