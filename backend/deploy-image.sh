#!/usr/bin/env bash
USAGE="<environment> <image-tag>"
# shellcheck source=lib/init.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/init.sh"
# shellcheck source=lib/deploy.sh
source "${INFRA_ROOT}/lib/deploy.sh"

# Deploys an image that is already in ECR: tell the instance to run it
# (deploy-remote.sh.tmpl), then wait for the load balancer to see it
# healthy. GitHub runs this after building, testing and pushing the image
# (.github/workflows/deploy-backend.yml); deploy-backend.sh runs it after
# doing that from a laptop.
IMAGE_TAG="${2:-}"
[[ "$IMAGE_TAG" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die "Usage: $0 ${USAGE}"
load_backend_ids

log_info "Deploying ${IMAGE_TAG}..."
run_on_instance "$IMAGE_TAG" "order-pool ${ENVIRONMENT} backend deploy ${IMAGE_TAG:0:12}" \
  || die "Deployment failed — see the remote output above. If the new container started but never got healthy, the backend is down: run backend/rollback-backend.sh ${ENVIRONMENT} to go back to the last image that was healthy here."

log_info "Instance-side deployment succeeded. Waiting for the ALB target group to report healthy..."
wait_target_healthy "$TG_ARN" "$INSTANCE_ID" \
  || die "The instance's own health check passed, so this may just need a little longer — check: aws elbv2 describe-target-health --target-group-arn ${TG_ARN}"

put_output "$ENVIRONMENT" "backend/last-release-id" "$IMAGE_TAG"
log_info "Deployment complete — ${IMAGE_TAG} is live and healthy behind the ALB."
log_info "Verify:  curl -sf https://${BACKEND_DOMAIN}/ready"
log_info "Logs:    aws logs tail ${LOG_GROUP_NAME} --follow"
