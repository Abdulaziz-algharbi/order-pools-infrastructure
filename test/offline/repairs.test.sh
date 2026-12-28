#!/usr/bin/env bash
# Re-running a script over something half-made or changed: it finishes or
# corrects it, or says what a person has to do.
source "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

# rerun SCRIPT PATTERN ANSWER CASE — runs SCRIPT where everything exists,
# except that a call matching PATTERN (its name and --query) gets ANSWER.
rerun() {
  new_world existing
  use_state
  printf 'override() { case "$CALL $QUERY" in %s) printf %s ;; *) return 1 ;; esac; }\n' "$2" "$3" > "${FAKE_DIR}/override.sh"
  run "$1" dev
  succeeds "$1, $4"
}

rerun network/03-internet-gateway.sh '*Attachments*' '0' "a gateway that was never attached"
contains "attaches it" "$(calls)" "attach-internet-gateway --internet-gateway-id igw-0fake --vpc-id vpc-0fake"
lacks "and makes no second one" "$(calls)" "create-internet-gateway"

rerun iam/01-ec2-instance-role.sh '*InstanceProfile.Roles*' '0' "a profile without its role"
contains "adds the role" "$(calls)" "add-role-to-instance-profile"
lacks "and makes no second profile" "$(calls)" "create-instance-profile"

rerun backend/01-ec2-instance.sh '*InstanceType*' '"t3.small\tstopped\n"' "a stopped instance"
contains "starts it" "$(calls)" "start-instances --instance-ids i-0fake"
lacks "without a warning about its size" "$OUTPUT" "terminating"

rerun backend/01-ec2-instance.sh '*InstanceType*' '"t3.micro\trunning\n"' "an instance of another size"
contains "says it can't change that" "$OUTPUT" "It's a t3.micro, while config/dev.env says t3.small"
lacks "and leaves it running" "$(calls)" "terminate-instances"
lacks "without starting it" "$(calls)" "start-instances"

new_world existing
use_state
echo 'override() { [[ "$QUERY" == *TargetGroups*Port ]] && echo 9000; }' > "${FAKE_DIR}/override.sh"
run backend/03-target-group.sh dev
fails "backend/03-target-group.sh, another port"
contains "says so" "$OUTPUT" "It sends to port 9000"

new_world existing
use_state
echo 'override() { [[ "$CALL" == "cloudfront list-distributions" ]] && echo None; }' > "${FAKE_DIR}/override.sh"
run backend/08-cloudfront.sh dev
fails "backend/08-cloudfront.sh, another domain name"
lacks "makes no second distribution" "$(calls)" "create-distribution"
equals "and keeps the first one's ID" "$(get_param /order-pool/dev/state/backend/distribution-id)" "EAPIFAKE"

run iam/01-ec2-instance-role.sh dev
contains "the instance role's trust policy is applied again" "$(calls)" "update-assume-role-policy --role-name order-pool-dev-ec2-role"

finish
