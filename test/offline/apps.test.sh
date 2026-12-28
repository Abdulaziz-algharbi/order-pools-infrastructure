#!/usr/bin/env bash
# deploy-apps.sh (what brings the apps back after a rebuild), the frontend
# deploy from a laptop, and status.sh.
source "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

apps_world() {
  new_world existing
  use_state
  fill_in_secrets
}

apps_world
ANSWERS=yes run ./deploy-apps.sh dev
succeeds "deploy-apps.sh"
all_answered "deploy-apps.sh"
matches_snapshot deploy-apps

apps_world
cp "${FAKE_ROOT}/config/dev.secrets.env.example" "${FAKE_ROOT}/config/dev.secrets.env"
ANSWERS=yes run ./deploy-apps.sh dev
fails "deploy-apps.sh with the template's login secrets"
equals "stops before changing anything" "$(calls | grep -cE 'iam|put-parameter|gh workflow')" "0"

apps_world
ANSWERS=no run ./deploy-apps.sh dev
fails "deploy-apps.sh waits for the Atlas allow-list"
lacks "and deploys nothing until then" "$(calls)" "gh workflow run"

apps_world
echo 'tool() { if [[ "$*" == "gh variable get"* ]]; then echo true; fi; }' > "${FAKE_DIR}/tools.sh"
ANSWERS=yes run ./deploy-apps.sh dev
contains "it says so when a repo's deploys are paused" "$OUTPUT" "DEPLOY_PAUSED=true"

new_world fresh
fill_in_secrets
ANSWERS=$'owner@example.com\nyes' run ./deploy.sh dev
succeeds "deploy.sh with a secrets file"
contains "goes on to deploy the apps" "$(calls)" "gh workflow run deploy.yml --repo Abdulaziz-algharbi/order-pools-app"

echo " frontend"
new_world fresh
use_state
APP="${WORLD}/frontend"
mkdir -p "${APP}/dist" && touch "${APP}/package.json" "${APP}/dist/index.html"
echo 'tool() { if [[ "$*" == "npm run build" ]]; then echo "api: ${VITE_API_BASE_URL}" >> "${FAKE_DIR}/calls.log"; fi; }' > "${FAKE_DIR}/tools.sh"
run frontend/deploy-frontend.sh dev "$APP"
succeeds "deploy-frontend.sh"
all_answered "deploy-frontend.sh"
matches_snapshot frontend-deploy
equals "new files, then index.html, then the old ones go" \
  "$(calls | grep -oE 's3 (sync|cp)|--delete|wait invalidation' | tr '\n' ' ')" \
  "s3 sync s3 sync s3 cp wait invalidation s3 sync --delete s3 sync --delete "
# Their own workflow does it too, in the app's repo (absent in CI).
APP_WORKFLOW="${REPO}/../order-pools-app/.github/workflows/deploy.yml"
steps() { # FILE — its S3 and CloudFront commands, one per line, in the same words
  sed -e ':a' -e '/\\$/N' -e 's/\\\n *//' -e 'ta' "$1" | grep -vE '^[[:space:]]*#' \
    | grep -oE 'aws (s3|cloudfront) .*' \
    | sed -e 's/"//g' -e 's/)$//' -e 's/\${DIST_DIR}/dist/g; s/\$DIST_DIR/dist/g; s/\${BUCKET}/$BUCKET/g' \
      -e 's/\$FOREVER/public,max-age=31536000,immutable/; s/\$AN_HOUR/public,max-age=3600/' -e "s/'//g"
}
if [[ -f "$APP_WORKFLOW" ]]; then
  equals "the app's workflow takes the same steps" "$(steps "$APP_WORKFLOW")" "$(steps "${REPO}/frontend/deploy-frontend.sh")"
else
  echo "  skip  comparing with the app's workflow (not checked out here)"
fi

rm "${APP}/dist/index.html"
: > "${FAKE_DIR}/calls.log"
run frontend/deploy-frontend.sh dev "$APP"
fails "a build without index.html"
lacks "changes nothing online" "$(calls)" "aws[eu-north-1] s3"

echo " status.sh"
for mode in fresh existing; do
  new_world "$mode"
  [[ "$mode" == "existing" ]] && use_state
  run ./status.sh dev
  succeeds "status.sh (${mode})"
  all_answered "status.sh (${mode})"
  equals "status.sh (${mode}) only reads" "$(calls | grep -E '^aws[^ ]* [a-z0-9]+ (create|put|delete|update|modify|run|terminate)' || true)" ""
  [[ "$mode" == "fresh" ]] || contains "shows how the alarms are" "$OUTPUT" $'order-pool-dev-many-errors\tALARM'
done

new_world existing
use_state
echo 'override() { [[ "$CALL" == "cloudwatch describe-alarms" ]] && exit 254; return 1; }' > "${FAKE_DIR}/override.sh"
run ./status.sh dev
succeeds "status.sh when the alarms can't be read"
contains "says so" "$OUTPUT" "could not be read"
contains "and goes on" "$OUTPUT" "Frontend"

finish
