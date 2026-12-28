#!/usr/bin/env bash
# Deploying and rolling back the backend: what the laptop sends, and what
# the script it sends does on the instance.
source "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"
URI=111122223333.dkr.ecr.eu-north-1.amazonaws.com/order-pool-dev-backend

# deployable_world — an environment that's up, and a backend checkout.
deployable_world() {
  new_world "${1:-fresh}"
  use_state
  set_param /order-pool/dev/backend/JWT_TOKEN_SECRET 'a$b c='
  set_param /order-pool/dev/backend/PORT 9999
  APP="${WORLD}/backend"
  mkdir -p "$APP" && touch "${APP}/Dockerfile"
  # Fixed dates, so that the commit (the image's tag) is the same every run.
  local date="2026-01-01T00:00:00Z"
  git -C "$APP" init -q
  git -C "$APP" add -A
  GIT_AUTHOR_DATE="$date" GIT_COMMITTER_DATE="$date" \
    git -C "$APP" -c user.name=t -c user.email=t@example.com commit -q -m x
  SHA="$(git -C "$APP" rev-parse HEAD)"
}

echo " from the laptop"
deployable_world
run backend/deploy-backend.sh dev "$APP"
succeeds "deploy-backend.sh"
all_answered "deploy-backend.sh"
matches_snapshot backend-deploy
contains "builds for the instance's CPU" "$(calls)" "docker build --platform linux/amd64 -t ${URI}:${SHA}"
contains "pushes the commit's image" "$(calls)" "docker push ${URI}:${SHA}"
contains "sends the script for that image" "$(cat "${FAKE_DIR}/sent-script.sh")" "IMAGE_TAG=\"${SHA}\""
equals "with every placeholder filled in" "$(grep -oE '__[A-Z_]+__' "${FAKE_DIR}/sent-script.sh" || true)" ""
equals "and records the release" "$(get_param /order-pool/dev/state/backend/last-release-id)" "$SHA"

deployable_world existing
run backend/deploy-backend.sh dev "$APP"
succeeds "a commit CI already built"
lacks "isn't built again" "$(calls)" "docker build"

deployable_world
touch "${APP}/uncommitted"
run backend/deploy-backend.sh dev "$APP"
contains "uncommitted changes get their own tag" "$(calls)" "docker push ${URI}:${SHA}-dirty-"

deployable_world
cat > "${FAKE_DIR}/override.sh" <<'O'
override() { [[ "$CALL" == "ssm get-command-invocation" && "$QUERY" == "Status" ]] && echo Failed; }
O
run backend/deploy-backend.sh dev "$APP"
fails "a deploy that fails on the instance fails here"
equals "and isn't recorded as the release" "$(get_param /order-pool/dev/state/backend/last-release-id)" ""

deployable_world
cat > "${FAKE_DIR}/override.sh" <<'O'
override() { [[ "$CALL" == "ssm get-command-invocation" && "$QUERY" == "Status" ]] && echo InProgress; }
O
run backend/deploy-backend.sh dev "$APP"
fails "a command that never finishes is given up on"
contains "after 10 minutes" "$OUTPUT" "Still InProgress after 600s"

deployable_world
ANSWERS=yes run backend/rollback-backend.sh dev
succeeds "rollback-backend.sh"
matches_snapshot backend-rollback
contains "asks for the previous image" "$(cat "${FAKE_DIR}/sent-script.sh")" 'IMAGE_TAG="previous"'

deployable_world
ANSWERS=no run backend/rollback-backend.sh dev
fails "a rollback nobody confirmed"
lacks "sends nothing" "$(calls)" "send-command"

deployable_world
ANSWERS=yes run backend/rollback-backend.sh dev abc123
contains "a rollback can name an image" "$(cat "${FAKE_DIR}/sent-script.sh")" 'IMAGE_TAG="abc123"'
WORLD_ROLLED_BACK="${WORLD}/rolled-back.sh"
cp "${FAKE_DIR}/sent-script.sh" "$WORLD_ROLLED_BACK"
run backend/deploy-backend.sh dev "$APP"
equals "deploy and rollback send the same script but for the tag" \
  "$(sed "s/${SHA}/abc123/" "${FAKE_DIR}/sent-script.sh")" "$(cat "${WORLD}/rolled-back.sh")"

# The load balancer has the last word.
deployable_world
cat > "${FAKE_DIR}/override.sh" <<'O'
override() { [[ "$CALL" == "elbv2 describe-target-health" ]] && echo unhealthy; }
O
run backend/deploy-backend.sh dev "$APP"
fails "a release the load balancer finds unhealthy"
equals "isn't recorded" "$(get_param /order-pool/dev/state/backend/last-release-id)" ""

# What GitHub runs: a runner has no local cache, and only the image's tag.
new_world fresh
use_state
run backend/deploy-image.sh dev abc123
succeeds "deploy-image.sh, as GitHub runs it"
equals "sends the same script as a deploy from a laptop" \
  "$(cat "${FAKE_DIR}/sent-script.sh")" "$(cat "${WORLD_ROLLED_BACK}")"
equals "and records the release" "$(get_param /order-pool/dev/state/backend/last-release-id)" "abc123"
for bad in "" "a b" 'x|y' '-x' '$(id)'; do
  new_world fresh
  use_state
  run backend/deploy-image.sh dev "$bad"
  fails "'${bad}' isn't an image tag"
  lacks "and nothing is sent" "$(calls)" "send-command"
done

echo " on the instance"
# on_instance TAG — runs the script that rollback-backend.sh really sends
# for that tag, with /opt/... moved into the world.
on_instance() {
  local home="${WORLD}/opt/order-pool-backend"
  mkdir -p "${home}/shared"
  HISTORY="${home}/deployed-tags"; ENV_FILE="${home}/shared/.env"; COMPOSE="${home}/compose.yml"
  ANSWERS=yes run backend/rollback-backend.sh dev "$1"
  sed "s|\"/opt/|\"${WORLD}/opt/|" "${FAKE_DIR}/sent-script.sh" > "${FAKE_ROOT}/remote.sh"
  if grep -vE '^[[:space:]]*#' "${FAKE_ROOT}/remote.sh" | grep -F /opt/ | grep -qvF "$WORLD"; then
    echo "The deploy script would write to this machine's /opt — not running it." >&2; exit 1
  fi
  : > "${FAKE_DIR}/calls.log"
  run ./remote.sh
}

deployable_world
on_instance aaa
succeeds "a healthy deploy"
all_answered "the remote script"
matches_snapshot instance-deploy
matches_snapshot instance-compose "$COMPOSE"
contains "runs that image" "$(cat "$COMPOSE")" "image: ${URI}:aaa"
contains "on the app's own port, whatever PORT says" "$(cat "$COMPOSE")" 'PORT: "8000"'
contains "a secret with \$, space and = is written as it is" "$(cat "$ENV_FILE")" 'JWT_TOKEN_SECRET=a$b c='
equals "only root can read the settings" "$(ls -l "$ENV_FILE" | cut -c1-10)" "-rw-------"
equals "the admins are seeded before the container is replaced" \
  "$(calls | grep -oE 'seed-admins|up -d' | tr '\n' ' ')" "seed-admins up -d "
contains "it is written in the history" "$(cat "$HISTORY")" " aaa"

on_instance bbb
# Three images on disk; aaa and bbb are among the last deployed.
cat > "${FAKE_DIR}/tools.sh" <<'T'
tool() { if [[ "$*" == "docker image ls"* ]]; then printf 'aaa\nbbb\nold\n'; fi; }
T
on_instance bbb
equals "only an image that wasn't deployed lately is removed" "$(calls | grep 'image rm')" "docker image rm ${URI}:old"
# `docker compose ps` answers with the image that's running.
cat > "${FAKE_DIR}/tools.sh" <<T
tool() { if [[ "\$*" == *" ps --format"* ]]; then echo "${URI}:bbb"; fi; }
T
on_instance previous
succeeds "rolling back"
contains "goes to the image before" "$(cat "$COMPOSE")" "image: ${URI}:aaa"
on_instance bbb

cat > "${FAKE_DIR}/tools.sh" <<'T'
tool() { [[ "$1" != "curl" ]]; }
T
on_instance ccc
fails "a release that never gets ready"
lacks "isn't written in the history" "$(cat "$HISTORY")" "ccc"
cat > "${FAKE_DIR}/tools.sh" <<T
tool() { if [[ "\$*" == *" ps --format"* ]]; then echo "${URI}:ccc"; fi; }
T
on_instance previous
contains "and rolling back from it returns to the last healthy one" "$(cat "$COMPOSE")" "image: ${URI}:bbb"

cat > "${FAKE_DIR}/tools.sh" <<'T'
tool() { [[ "$*" != *seed-admins* ]]; }
T
: > "${FAKE_DIR}/calls.log"
on_instance ddd
fails "a release whose seed fails"
lacks "leaves the running container alone" "$(calls)" "up -d"

finish
