#!/usr/bin/env bash
# lib/cloudfront.sh on a distribution that exists: left alone when nothing
# differs, updated without losing what AWS filled in when something does.
source "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"
SCRIPT=backend/08-cloudfront.sh

# What AWS would answer: our settings, its own defaults added, and a list
# in another order.
new_world fresh
use_state
run $SCRIPT dev
succeeds "a new distribution"
created="$(calls | sed -nE "s/.*create-distribution --distribution-config '(.*)' --query.*/\1/p")"
answer="$(jq '{ETag: "E7", DistributionConfig: (. + {HttpVersion: "http2", WebACLId: "kept"}
  | .Origins.Items[0] += {ConnectionAttempts: 3, OriginPath: ""}
  | .DefaultCacheBehavior.AllowedMethods.Items |= reverse)}' <<<"$created")"

existing_world() {
  new_world existing
  use_state
  printf '%s' "$1" > "${FAKE_DIR}/distribution.json"
}
existing_world "$answer"
run $SCRIPT dev
succeeds "a second run"
lacks "changes nothing" "$(calls)" "update-distribution"

existing_world "$(jq '.DistributionConfig.Origins.Items[0].DomainName = "old-alb.example.com"' <<<"$answer")"
run $SCRIPT dev
succeeds "after the load balancer was rebuilt"
updated="$(calls | sed -nE "s/.*update-distribution --id EAPIFAKE --if-match E7 --distribution-config '(.*)'$/\1/p")"
equals "points at the new one, and keeps the rest" \
  "$(jq -S '.DefaultCacheBehavior.AllowedMethods.Items |= sort' <<<"$updated")" \
  "$(jq -S '.DistributionConfig | .DefaultCacheBehavior.AllowedMethods.Items |= sort' <<<"$answer")"

# Stopped halfway through the long wait, destroy.sh must still find it, and
# get past anything about CloudFront to what costs money.
for script in backend/08-cloudfront.sh frontend/02-cloudfront.sh; do
  new_world fresh
  use_state
  set_param "/order-pool/dev/state/${script%%/*}/distribution-id" None
  echo 'override() { [[ "$CALL" == "cloudfront wait" ]] && exit 255; return 1; }' > "${FAKE_DIR}/override.sh"
  run "$script" dev
  fails "${script}, interrupted"
  equals "has recorded its ID" "$(get_param "/order-pool/dev/state/${script%%/*}/distribution-id" | cut -c1-1)" "E"
done
new_world existing
use_state
echo 'override() { [[ "$CALL" == "cloudfront delete-response-headers-policy" ]] && exit 254; return 1; }' > "${FAKE_DIR}/override.sh"
ANSWERS=dev run ./destroy.sh dev
succeeds "destroy.sh when the headers can't be deleted"
contains "still ends the instance" "$(calls)" "terminate-instances"

# The number of proxies the app is told about is the number there are.
contains "the app is told about both proxies" "$(cat "${REPO}/backend/deploy-remote.sh.tmpl")" 'TRUSTED_PROXIES: "2"'

finish
