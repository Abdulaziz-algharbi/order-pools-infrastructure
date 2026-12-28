#!/usr/bin/env bash
# shellcheck source=lib/init.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/init.sh"

VPC_ID="$(get_output "$ENVIRONMENT" network/vpc-id)"
INSTANCE_ID="$(get_output "$ENVIRONMENT" backend/instance-id)"
for v in VPC_ID INSTANCE_ID; do
  [[ -n "${!v}" && "${!v}" != "None" ]] || die "${v} missing — run the network/ and backend/01-ec2-instance.sh scripts first."
done

TG_NAME="${PROJECT}-${ENVIRONMENT}-backend-tg"

# --- What a target group is, and why the health check matters --------
# A target group is the ALB's list of "where do I actually send traffic"
# plus the rule for deciding whether each target is currently healthy
# enough to receive it. `/ready` (mounted directly on the Express app,
# not under /api — see order-pools-backend/src/app.ts) answers 200 only
# while the app's MongoDB connection is up, so a target that can't reach
# its database stops getting traffic. (`/ping` only says the process is
# alive: it would pass with no database.)
HEALTH_CHECK=(--health-check-protocol HTTP --health-check-path /ready
  --health-check-interval-seconds 15 --health-check-timeout-seconds 5
  --healthy-threshold-count 2 --unhealthy-threshold-count 3)
log_info "Checking for an existing target group ${TG_NAME}..."
TG_ARN="$(aws elbv2 describe-target-groups --names "$TG_NAME" \
  --query 'TargetGroups[0].TargetGroupArn' --output text 2>/dev/null || true)"

if [[ -n "$TG_ARN" && "$TG_ARN" != "None" ]]; then
  log_info "Found existing target group: ${TG_ARN} — reusing it."
  CURRENT_PORT="$(aws elbv2 describe-target-groups --target-group-arns "$TG_ARN" --query 'TargetGroups[0].Port' --output text)"
  [[ "$CURRENT_PORT" == "$BACKEND_PORT" ]] \
    || die "It sends to port ${CURRENT_PORT}, while BACKEND_PORT is ${BACKEND_PORT}, and AWS can't change that. Put BACKEND_PORT back, or destroy and rebuild the environment."
  aws elbv2 modify-target-group --target-group-arn "$TG_ARN" "${HEALTH_CHECK[@]}" >/dev/null
else
  log_info "Creating target group ${TG_NAME} (HTTP:${BACKEND_PORT}, health check /ready)..."
  TG_ARN="$(aws elbv2 create-target-group \
    --name "$TG_NAME" \
    --protocol HTTP \
    --port "$BACKEND_PORT" \
    --vpc-id "$VPC_ID" \
    --target-type instance \
    "${HEALTH_CHECK[@]}" \
    --tags "Key=Project,Value=${PROJECT}" "Key=Environment,Value=${ENVIRONMENT}" "Key=ManagedBy,Value=${TAG_MANAGED_BY}" \
    --query 'TargetGroups[0].TargetGroupArn' --output text)"
fi

log_info "Registering instance ${INSTANCE_ID} with the target group..."
# Re-registering an already-registered target is harmless — AWS just
# leaves it as-is, so this is safe to run on every re-run of this
# script without an extra existence check.
aws elbv2 register-targets --target-group-arn "$TG_ARN" --targets "Id=${INSTANCE_ID}"

put_output "$ENVIRONMENT" "backend/target-group-arn" "$TG_ARN"
log_info "Target group ready: ${TG_ARN}"
log_info "Verify manually:  aws elbv2 describe-target-health --target-group-arn ${TG_ARN}"
log_info "(It will show 'unhealthy' or 'initial' until deploy-backend.sh actually starts the app — that's expected right now.)"
log_info "Next: backend/04-alb.sh"
