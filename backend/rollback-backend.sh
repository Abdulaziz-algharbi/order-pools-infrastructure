#!/usr/bin/env bash
USAGE="<environment> [image-tag]"
# shellcheck source=lib/init.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/init.sh"
# shellcheck source=lib/deploy.sh
source "${INFRA_ROOT}/lib/deploy.sh"

# Optional: a specific image tag (a commit SHA in ECR) to go back to.
# Without it, the instance picks the one deployed before the current one
# (see deploy-remote.sh.tmpl). A deploy that fails goes back by itself:
# this is for a release that is healthy but wrong.
TARGET_TAG="${2:-previous}"

load_backend_ids

# A rollback is a deploy of an earlier image: the same remote script,
# with "previous" (or the tag given) instead of a new commit. It also
# re-reads the settings from SSM Parameter Store, so the image goes back
# but the configuration stays current.
confirm "This will replace the running backend container on ${INSTANCE_ID} with image '${TARGET_TAG}'."

run_on_instance "$TARGET_TAG" "order-pool ${ENVIRONMENT} backend rollback (${TARGET_TAG:0:12})" \
  || die "The rollback to '${TARGET_TAG}' failed (see the output above). $(explain_failure)"

log_info "Rollback succeeded on the instance. Checking target group health..."
wait_target_healthy "$TG_ARN" "$INSTANCE_ID" || log_warn "Target group not yet healthy — check manually."

# The instance says which image "previous" turned out to be.
put_output "$ENVIRONMENT" "backend/last-release-id" "$DEPLOYED_TAG"
log_info "Rollback complete: ${DEPLOYED_TAG} is running."
