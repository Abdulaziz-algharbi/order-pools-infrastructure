#!/usr/bin/env bash
# Putting a backend image that is already in ECR on the instance: the one
# implementation behind a deploy from a laptop (backend/deploy-backend.sh),
# from GitHub (backend/deploy-image.sh) and a rollback
# (backend/rollback-backend.sh). Only ever `source`d, after lib/init.sh.
# shellcheck source=/dev/null
source "${INFRA_ROOT}/lib/ssm.sh"

# load_backend_ids — reads what the provisioning scripts recorded.
# shellcheck disable=SC2034 # TG_ARN is for the scripts that source this
load_backend_ids() {
  local v
  INSTANCE_ID="$(get_output "$ENVIRONMENT" backend/instance-id)"
  TG_ARN="$(get_output "$ENVIRONMENT" backend/target-group-arn)"
  REPOSITORY_URI="$(get_output "$ENVIRONMENT" backend/ecr-repository-uri)"
  LOG_GROUP_NAME="$(get_output "$ENVIRONMENT" backend/log-group-name)"
  for v in INSTANCE_ID TG_ARN REPOSITORY_URI LOG_GROUP_NAME; do
    [[ -n "${!v}" && "${!v}" != "None" ]] || die "${v} missing for '${ENVIRONMENT}' — run ./deploy.sh ${ENVIRONMENT} first."
  done
}

# render_remote_script IMAGE_TAG — prints deploy-remote.sh.tmpl with its
# placeholders filled in.
render_remote_script() {
  sed \
    -e "s|__PROJECT__|${PROJECT}|g" \
    -e "s|__ENVIRONMENT__|${ENVIRONMENT}|g" \
    -e "s|__BACKEND_PORT__|${BACKEND_PORT}|g" \
    -e "s|__AWS_REGION__|${AWS_REGION}|g" \
    -e "s|__IMAGE_REPOSITORY__|${REPOSITORY_URI}|g" \
    -e "s|__IMAGE_TAG__|$1|g" \
    -e "s|__LOG_GROUP__|${LOG_GROUP_NAME}|g" \
    "${INFRA_ROOT}/backend/deploy-remote.sh.tmpl"
}

# run_on_instance IMAGE_TAG COMMENT — sends the script and waits for it.
# IMAGE_TAG may be "previous" (see deploy-remote.sh.tmpl).
run_on_instance() {
  local script status=0
  script="$(mktemp)"
  render_remote_script "$1" > "$script"
  log_info "Running it on ${INSTANCE_ID} via SSM (no SSH, no open port involved)..."
  ssm_run_script "$INSTANCE_ID" "$2" "$script" || status=$?
  rm -f "$script"
  return "$status"
}
