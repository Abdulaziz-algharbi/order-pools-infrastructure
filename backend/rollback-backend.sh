#!/usr/bin/env bash
USAGE="<environment> [image-tag]"
# shellcheck source=lib/init.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/init.sh"
# shellcheck source=lib/deploy.sh
source "${INFRA_ROOT}/lib/deploy.sh"

# Optional: a specific image tag (a commit SHA in ECR) to go back to.
# Without it, the instance picks: the last image that was healthy there
# if the latest deploy failed, otherwise the one deployed before the
# current one (see deploy-remote.sh.tmpl).
TARGET_TAG="${2:-previous}"

load_backend_ids

# A rollback is a deploy of an earlier image: the same remote script,
# with "previous" (or the tag given) instead of a new commit. It also
# re-reads the settings from SSM Parameter Store, so the image goes back
# but the configuration stays current.
confirm "This will replace the running backend container on ${INSTANCE_ID} with image '${TARGET_TAG}'."

run_on_instance "$TARGET_TAG" "order-pool ${ENVIRONMENT} backend rollback (${TARGET_TAG:0:12})" \
  || die "Rollback did not complete cleanly — the instance needs manual investigation (aws ssm start-session --target ${INSTANCE_ID}; then: cat /opt/${PROJECT}-backend/deployed-tags, docker compose -f /opt/${PROJECT}-backend/compose.yml ps -a)."

log_info "Rollback succeeded on the instance. Checking target group health..."
wait_target_healthy "$TG_ARN" "$INSTANCE_ID" || log_warn "Target group not yet healthy — check manually."

log_info "Rollback complete."
