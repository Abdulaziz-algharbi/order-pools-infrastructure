#!/usr/bin/env bash
# The alarms: what is watched, who is told, and that the words they look
# for are the ones the backend writes.
source "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"
SCRIPT=backend/07-alarms.sh

new_world fresh
use_state
ANSWERS=owner@example.com run $SCRIPT dev
succeeds "the first run"
all_answered "the first run"
matches_snapshot alarms-fresh
contains "says the address must be confirmed" "$OUTPUT" "Nothing is sent until owner@example.com clicks"

run $SCRIPT dev
succeeds "a second run"
equals "doesn't ask for the address again" "$(grep -c ALERT_EMAIL "${FAKE_ROOT}/config/dev.local.env")" "1"

new_world existing
use_state
ANSWERS=owner@example.com run $SCRIPT dev
succeeds "with the address subscribed already"
lacks "no second subscription" "$(calls)" "sns subscribe"
lacks "and nothing to confirm" "$OUTPUT" "Nothing is sent until"

# (A pending or removed subscription has no ARN.)
contains "only a confirmed subscription counts" "$(calls)" "starts_with(SubscriptionArn, 'arn:')"

new_world fresh
ANSWERS=owner@example.com run $SCRIPT dev
fails "without a load balancer"
lacks "nothing is created" "$(calls)" "put-metric-alarm"

for bad in "" 0 many; do
  new_world fresh
  use_state
  sed -i.bak "s/^ALARM_ERRORS=.*/ALARM_ERRORS=\"${bad}\"/" "${FAKE_ROOT}/config/common.env"
  ANSWERS=owner@example.com run $SCRIPT dev
  fails "ALARM_ERRORS='${bad}' is refused"
done

# A renamed field or message in the backend would silence an alarm, or set
# one off for good. Needs the backend next to this repo (absent in CI).
BACKEND="${REPO}/../order-pools-backend/src"
if [[ -d "$BACKEND" ]]; then
  equals "the backend writes the line reconciler-silent waits for" \
    "$(grep -c "logger.info('Payment reconciler run finished'" "${BACKEND}/services/payments/payment.reconciler.ts")" "1"
  for file in crash-handlers.ts:2 outbox/outbox.ts:2 db/indexes.ts:1; do
    equals "and the field needs-attention looks for, in ${file%:*}" \
      "$(grep -c 'needsAttention: true' "${BACKEND}/${file%:*}")" "${file#*:}"
  done
else
  echo "  skip  comparing with the backend's log (not checked out here)"
fi

finish
