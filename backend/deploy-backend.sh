#!/usr/bin/env bash
USAGE="<environment> [path-to-order-pools-backend]"
# shellcheck source=lib/init.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/init.sh"
# shellcheck source=lib/deploy.sh
source "${INFRA_ROOT}/lib/deploy.sh"

# Defaults to the sibling checkout — matches the orderPool/{infrastructure,
# order-pools-app,order-pools-backend} layout already assumed by this
# project.
BACKEND_REPO_PATH="${2:-${INFRA_ROOT}/../order-pools-backend}"
require_cmd docker git jq

# --- What this does ------------------------------------------------------
# The same deploy GitHub Actions runs on every push to main
# (order-pools-backend/.github/workflows/deploy.yml + this repo's
# .github/workflows/deploy-backend.yml), from a laptop:
#   1. build the backend's Docker image from your checkout,
#   2. push it to ECR, tagged with the commit,
#   3. tell the instance (SSM) to pull and run it (deploy-remote.sh.tmpl),
#   4. wait for the ALB to see it healthy.
# Unlike CI it doesn't run the tests first — run them yourself, e.g.
# `node scripts/run-api-tests.js --api-image=<tag>` in order-pools-backend.

BACKEND_REPO_PATH="$(cd "$BACKEND_REPO_PATH" && pwd)"
[[ -f "${BACKEND_REPO_PATH}/Dockerfile" ]] || die "No Dockerfile at ${BACKEND_REPO_PATH} — pass the correct order-pools-backend path as the 2nd argument."

load_backend_ids
REPOSITORY_NAME="$(get_output "$ENVIRONMENT" backend/ecr-repository-name)"
[[ -n "$REPOSITORY_NAME" && "$REPOSITORY_NAME" != "None" ]] || die "The ECR repository is missing — run backend/05-ecr-repository.sh first."

PARAM_COUNT="$(aws ssm get-parameters-by-path --path "/${PROJECT}/${ENVIRONMENT}/backend/" --query 'length(Parameters)' --output text)"
[[ "$PARAM_COUNT" != "0" ]] || die "No parameters found under /${PROJECT}/${ENVIRONMENT}/backend/ — run backend/env-to-ssm.sh first."

# The tag says exactly which code is in the image. A checkout with
# uncommitted changes isn't any commit, so it gets its own tag (with a
# timestamp — the repository's tags are immutable, so every such build
# needs a new one) rather than passing itself off as HEAD.
COMMIT="$(git -C "$BACKEND_REPO_PATH" rev-parse HEAD)"
if [[ -n "$(git -C "$BACKEND_REPO_PATH" status --porcelain)" ]]; then
  IMAGE_TAG="${COMMIT}-dirty-$(date -u +%Y%m%d%H%M%S)"
  log_warn "order-pools-backend has uncommitted changes — tagging this build ${IMAGE_TAG}."
else
  IMAGE_TAG="$COMMIT"
fi
IMAGE="${REPOSITORY_URI}:${IMAGE_TAG}"

if aws ecr describe-images --repository-name "$REPOSITORY_NAME" --image-ids "imageTag=${IMAGE_TAG}" >/dev/null 2>&1; then
  log_info "${IMAGE_TAG} is already in ECR (built by CI or an earlier run) — deploying that image as is."
else
  # --platform: the image must match the INSTANCE's CPU, not this
  # machine's. On an Apple Silicon Mac a plain build is arm64, which an
  # x86_64 t3 instance can't run; Docker emulates the other architecture
  # for the build (slower — a few minutes — but the result is native for
  # the instance).
  log_info "Building ${IMAGE} for ${IMAGE_PLATFORM}..."
  docker build --platform "$IMAGE_PLATFORM" -t "$IMAGE" "$BACKEND_REPO_PATH"

  log_info "Pushing to ECR..."
  # Your own AWS credentials, traded for a 12-hour registry token.
  aws ecr get-login-password | docker login --username AWS --password-stdin "${REPOSITORY_URI%%/*}"
  docker push "$IMAGE"
fi

"${INFRA_ROOT}/backend/deploy-image.sh" "$ENVIRONMENT" "$IMAGE_TAG"
