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
# IMAGE_TAG may be "previous" (see deploy-remote.sh.tmpl). REMOTE_RESULT is
# then what the script's RESULT line says, or empty if it never got there.
# 15 minutes: a slow pull, then twice up to 3 minutes of waiting for the
# app (the new release, and the one it goes back to). Succeeds only if the
# instance says it deployed something; DEPLOYED_TAG is then what.
run_on_instance() {
  local script status=0
  REMOTE_RESULT="unsent" # until the script has been sent
  script="$(mktemp)" || return 1
  render_remote_script "$1" > "$script" || return 1
  log_info "Running it on ${INSTANCE_ID} via SSM (no SSH, no open port involved)..."
  ssm_run_script "$INSTANCE_ID" "$2" "$script" 900 || status=$?
  # shellcheck disable=SC2153 # both set by ssm_run_script
  [[ "$SSM_SENT" == "false" ]] || REMOTE_RESULT="$(sed -n 's/^RESULT: //p' <<<"$SSM_STDOUT" | tail -n 1)"
  rm -f "$script"
  [[ "$status" -eq 0 && "$REMOTE_RESULT" == "deployed "?* ]] || return 1
  # shellcheck disable=SC2034 # for the scripts that source this
  DEPLOYED_TAG="${REMOTE_RESULT#deployed }"
}

# explain_failure — one sentence on what is running after a failed deploy.
explain_failure() {
  case "$REMOTE_RESULT" in
    unsent) echo "Nothing reached the instance: whatever ran there before still does." ;;
    none) echo "It failed before starting anything, and no backend was running before it: there is NO BACKEND running. Fix what the lines above say, then deploy again." ;;
    kept) echo "It failed before the backend that was there was touched. Check that it still answers: curl -sf https://${BACKEND_DOMAIN}/ready" ;;
    deployed*) echo "In fact ${REMOTE_RESULT#deployed } IS running and healthy, but a step after that failed on the instance. Fix that and deploy again." ;;
    went-back*) echo "The backend went back to ${REMOTE_RESULT#went-back } (with its settings), which is healthy." ;;
    busy) echo "Another deploy or rollback is still running on the instance. Try again when it's done." ;;
    down) echo "The BACKEND IS DOWN: neither this release nor an earlier one is healthy. Read the log lines above, then fix and deploy again, or name an image: backend/rollback-backend.sh ${ENVIRONMENT} <image-tag>." ;;
    *) echo "It isn't known what is running: the instance never reported back. Check: curl -sf https://${BACKEND_DOMAIN}/ready" ;;
  esac
}
