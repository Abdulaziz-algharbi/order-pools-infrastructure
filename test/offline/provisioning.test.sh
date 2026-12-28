#!/usr/bin/env bash
# What deploy.sh, destroy.sh and the one-off setup scripts ask AWS to do,
# compared with a recording. A refactor must leave the recordings alone.
source "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

new_world fresh
ANSWERS=owner@example.com run ./deploy.sh dev
succeeds "deploy.sh on an empty account"
all_answered "deploy.sh, fresh"
matches_snapshot deploy-fresh
equals "the instance's ID is recorded for the other scripts" "$(get_param /order-pool/dev/state/backend/instance-id)" "i-0fake"

new_world existing
ANSWERS=owner@example.com run ./deploy.sh dev
succeeds "deploy.sh when everything is there already"
all_answered "deploy.sh, existing"
matches_snapshot deploy-existing
# (create-topic answers with the topic that exists)
equals "a second run creates nothing" \
  "$(calls | grep -E '^aws[^ ]* [a-z0-9]+ (create|run|request|allocate)-' | grep -v 'sns create-topic' || true)" ""

new_world existing
use_state
set_param /order-pool/dev/backend/JWT_TOKEN_SECRET secret
ANSWERS=dev run ./destroy.sh dev
succeeds "destroy.sh"
all_answered "destroy.sh"
matches_snapshot destroy
equals "no parameter is left, secrets included" "$(ls "${FAKE_DIR}/ssm")" ""

new_world existing
use_state
for typed in prod yes ""; do
  ANSWERS="$typed" run ./destroy.sh dev
  fails "destroy.sh refuses when '${typed}' is typed"
done
equals "and it deleted nothing" "$(calls | grep -E ' (delete|terminate|rm)' || true)" ""

new_world fresh
ANSWERS=dev run ./destroy.sh dev
succeeds "destroy.sh when there's nothing left"
equals "deletes nothing" "$(calls | grep -E ' (delete|terminate|rm)' || true)" ""

# AWS refuses to delete a target group for a few seconds after its load
# balancer is gone.
new_world existing
use_state
cat > "${FAKE_DIR}/override.sh" <<'O'
override() {
  [[ "$CALL" == "elbv2 delete-target-group" ]] || return 1
  echo x >> "${FAKE_DIR}/tries"; [[ "$(wc -l < "${FAKE_DIR}/tries")" -ge 3 ]] || exit 1
}
O
ANSWERS=dev run ./destroy.sh dev
succeeds "destroy.sh retries a target group that's still in use"
contains "and goes on to the end" "$(calls)" "delete-vpc"

new_world fresh
run iam/02-github-oidc-roles.sh dev
succeeds "GitHub roles"
all_answered "GitHub roles"
matches_snapshot github-roles
lacks "GitHub gets no access to the app's secrets" "$(calls)" "parameter/order-pool/dev/backend"
lacks "and no role to run deploy.sh" "$(calls)" "infra-deploy --assume"

new_world existing
run iam/02-github-oidc-roles.sh dev
succeeds "GitHub roles, over an older setup"
all_answered "GitHub roles, over an older setup"
contains "deletes the unused role" "$(calls)" "iam delete-role --role-name order-pool-dev-infra-deploy"
contains "and the policy that reached the secrets" "$(calls)" "iam delete-role-policy --role-name order-pool-dev-backend-deploy --policy-name order-pool-dev-backend-secrets-scope"

new_world fresh
cp "${FAKE_ROOT}/config/dev.secrets.env.example" "${FAKE_ROOT}/config/dev.secrets.env"
run email/01-ses.sh dev
succeeds "SES setup"
all_answered "SES setup"
matches_snapshot ses
contains "the new SMTP user is in the secrets file" "$(cat "${FAKE_ROOT}/config/dev.secrets.env")" "SMTP_USER=AKIAFAKE"
equals "its password is the one AWS's own algorithm gives" \
  "$(grep ^SMTP_PASS= "${FAKE_ROOT}/config/dev.secrets.env")" "SMTP_PASS=BJUqjSF8gOBKvqkACLsMhDJmu6c5DZJjN2hay7r2i/Dy"
lacks "the IAM secret key is never printed" "$OUTPUT" "fake-secret"

finish
