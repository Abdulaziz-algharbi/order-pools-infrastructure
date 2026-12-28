#!/usr/bin/env bash
USAGE="<environment> [path-to-order-pools-app]"
# shellcheck source=lib/init.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/init.sh"

# Sibling checkout default, same convention as deploy-backend.sh.
FRONTEND_REPO_PATH="${2:-${INFRA_ROOT}/../order-pools-app}"

FRONTEND_REPO_PATH="$(cd "$FRONTEND_REPO_PATH" && pwd)"
[[ -f "${FRONTEND_REPO_PATH}/package.json" ]] || die "No package.json at ${FRONTEND_REPO_PATH} — pass the correct order-pools-app path as the 2nd argument."

BUCKET_NAME="$(get_output "$ENVIRONMENT" frontend/bucket-name)"
DIST_ID="$(get_output "$ENVIRONMENT" frontend/distribution-id)"
for v in BUCKET_NAME DIST_ID; do
  [[ -n "${!v}" && "${!v}" != "None" ]] || die "${v} missing — run the frontend/ and dns-tls/ scripts first."
done

# --- Why the API URL is injected here, not read from a committed file --
# order-pools-app/.env.production currently holds a RELATIVE
# VITE_API_BASE_URL (correct for the old same-origin nginx setup, wrong
# now that CloudFront/S3 and the ALB are different origins). Rather than
# hardcode one absolute URL into that committed file — which would make
# a `dev` build and a future `prod` build fight over the same value —
# this exports VITE_API_BASE_URL as a real environment variable before
# building. Vite's own documented precedence rule is that a variable
# already present in the process environment overrides anything in a
# .env file, specifically so a single command-line/CI value can target
# different backends per environment without editing tracked files.
log_info "Building frontend from ${FRONTEND_REPO_PATH} (VITE_API_BASE_URL=https://${BACKEND_DOMAIN}/api/v1)..."
(
  cd "$FRONTEND_REPO_PATH"
  export VITE_API_BASE_URL="https://${BACKEND_DOMAIN}/api/v1"
  npm ci
  npm run build
)

DIST_DIR="${FRONTEND_REPO_PATH}/dist"
[[ -f "${DIST_DIR}/index.html" ]] || die "Build did not produce dist/index.html — check the build output above."

# --- The order matters ------------------------------------------------
# A visitor holds either the old index.html or the new one, and the files
# it names must be there in both cases. So the new files go up first, then
# index.html, and the old files are removed only once CloudFront has
# stopped serving the old index.html. If this stops halfway, the site
# works: with the old version or the new one. order-pools-app's own
# deploy workflow does the same; change them together.
#
# Everything in assets/ has a hash of its content in its name
# (index-a1b2c3.js), so it can be cached forever. index.html names those
# files and must never be stale. The rest (favicon.svg) keeps its name when
# it changes, so it's cached for an hour.
BUCKET="s3://${BUCKET_NAME}"
FOREVER="public,max-age=31536000,immutable"
AN_HOUR="public,max-age=3600"

log_info "Uploading the new files to ${BUCKET}, next to the old ones..."
aws s3 sync "${DIST_DIR}/assets" "${BUCKET}/assets" --cache-control "$FOREVER"
aws s3 sync "$DIST_DIR" "$BUCKET" --exclude "assets/*" --exclude index.html --cache-control "$AN_HOUR"

log_info "Switching to them (index.html)..."
aws s3 cp "${DIST_DIR}/index.html" "${BUCKET}/index.html" --cache-control "no-cache"

# `/*` is billed as one path, and the first 1,000 a month are free.
log_info "Clearing CloudFront's copy (distribution ${DIST_ID})..."
INVALIDATION_ID="$(aws cloudfront create-invalidation --distribution-id "$DIST_ID" --paths "/*" \
  --query 'Invalidation.Id' --output text)"
aws cloudfront wait invalidation-completed --distribution-id "$DIST_ID" --id "$INVALIDATION_ID"

log_info "Removing the files of older builds..."
aws s3 sync "${DIST_DIR}/assets" "${BUCKET}/assets" --delete --cache-control "$FOREVER"
aws s3 sync "$DIST_DIR" "$BUCKET" --delete --exclude "assets/*" --exclude index.html --cache-control "$AN_HOUR"

log_info "Deployment complete."
log_info "Verify:  curl -sI https://${FRONTEND_DOMAIN}/ | head -n1"
