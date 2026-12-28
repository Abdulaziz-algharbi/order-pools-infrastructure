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
override() {
  [[ "$CALL" == "ssm get-command-invocation" ]] || return 1
  if [[ "$QUERY" == "Status" ]]; then echo InProgress; else echo; fi
}
O
run backend/deploy-backend.sh dev "$APP"
fails "a command that never finishes is given up on"
contains "after 15 minutes" "$OUTPUT" "Still InProgress after 900s"
contains "without guessing what is running" "$OUTPUT" "isn't known what is running"

deployable_world
ANSWERS=yes run backend/rollback-backend.sh dev
succeeds "rollback-backend.sh"
matches_snapshot backend-rollback
equals "records the image the instance picked" "$(get_param /order-pool/dev/state/backend/last-release-id)" "theonebefore"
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

# What the instance reports is what the person is told.
told() {
  deployable_world
  cat > "${FAKE_DIR}/override.sh" <<O
override() {
  [[ "\$CALL" == "ssm get-command-invocation" ]] || return 1
  case "\$QUERY" in Status) echo Failed ;; StandardOutputContent) printf 'x\nRESULT: $1\n' ;; *) echo ;; esac
}
O
  run backend/deploy-image.sh dev abc123
  fails "a deploy that ends as '$1'"
  contains "says so" "$OUTPUT" "$2"
  equals "and records nothing" "$(get_param /order-pool/dev/state/backend/last-release-id)" ""
}
told "deployed abc123" "IS running and healthy"
told "kept" "Check that it still answers: curl -sf https://dev-api.aziz-g.click/ready"
told "none" "NO BACKEND running"
told "went-back old1" "went back to old1"
told "down" "BACKEND IS DOWN"
told "busy" "still running on the instance"

# Success counts only if the instance says what it deployed.
deployable_world
cat > "${FAKE_DIR}/override.sh" <<'O'
override() { [[ "$CALL" == "ssm get-command-invocation" && "$QUERY" == "StandardOutputContent" ]] && echo "(cut off)"; }
O
ANSWERS=yes run backend/rollback-backend.sh dev
fails "a rollback that doesn't say what it did"

# AWS refuses the command (a missing permission): no waiting for an answer.
deployable_world
echo 'override() { [[ "$CALL" == "ssm send-command" ]] && exit 254; return 1; }' > "${FAKE_DIR}/override.sh"
run backend/deploy-image.sh dev abc123
fails "a command AWS refuses"
contains "stops at once" "$OUTPUT" "Nothing reached the instance"
lacks "without asking how it went" "$(calls)" "get-command-invocation"

deployable_world
run backend/deploy-image.sh dev previous
fails "deploying 'previous'"
contains "names the script for that" "$OUTPUT" "rollback-backend.sh dev"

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
  APP_HOME="$home"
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
equals "the indexes, then the admins, before the container is replaced" \
  "$(calls | grep -oE 'build-indexes|seed-admins|up -d' | tr '\n' ' ')" "build-indexes seed-admins up -d "
contains "it is written in the history" "$(cat "$HISTORY")" " aaa"
equals "and its last line says so" "$(tail -n 1 <<<"$OUTPUT")" "RESULT: deployed aaa"
equals "a copy of the settings is root's alone too" "$(ls -l "${APP_HOME}/last-good/.env" | cut -c1-10)" "-rw-------"

# A second one while the first is still running.
cat > "${FAKE_DIR}/tools.sh" <<'T'
tool() { [[ "$1" != "flock" ]]; }
T
touch "${ENV_FILE}.new" "${COMPOSE}.new" # the other one's, half written
on_instance zzz
fails "a deploy while another one runs"
contains "says so" "$OUTPUT" "RESULT: busy"
lacks "and does nothing" "$(calls)" "docker"
equals "to the other one's files either" "$([[ -e "${ENV_FILE}.new" && -e "${COMPOSE}.new" ]] && echo there)" "there"
equals "the lock is a file every deploy shares" "$([[ -e "${APP_HOME}/deploy.lock" ]] && echo yes)" "yes"
rm "${FAKE_DIR}/tools.sh" "${ENV_FILE}.new" "${COMPOSE}.new"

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

# ready_only_for TAG — /ready answers only while compose.yml runs TAG.
ready_only_for() {
  cat > "${FAKE_DIR}/tools.sh" <<T
tool() {
  [[ "\$1" != "curl" ]] || grep -q "image: ${URI}:$1\$" "$COMPOSE"
}
T
}
set_param /order-pool/dev/backend/JWT_TOKEN_SECRET 'a new, wrong setting'
ready_only_for bbb
on_instance ccc
fails "a release that never gets ready"
contains "is replaced by the last healthy one" "$OUTPUT" "RESULT: went-back bbb"
contains "which runs again" "$(cat "$COMPOSE")" "image: ${URI}:bbb"
contains "with the settings it had" "$(cat "$ENV_FILE")" 'JWT_TOKEN_SECRET=a$b c='
lacks "the failed one isn't in the history" "$(cat "$HISTORY")" "ccc"
lacks "and its image isn't taken for a healthy one's" "$(cat "${APP_HOME}/last-good/compose.yml")" "ccc"

# The same image, broken by a setting alone.
cat > "${FAKE_DIR}/tools.sh" <<T
tool() { [[ "\$1" != "curl" ]] || ! grep -q wrong "$ENV_FILE"; }
T
on_instance bbb
fails "a wrong setting for the same image"
contains "is undone too" "$OUTPUT" "RESULT: went-back bbb"

# Compose itself refuses to start the new one.
cat > "${FAKE_DIR}/tools.sh" <<T
tool() { [[ "\$*" != *" up -d"* ]] || ! grep -q ":ccc" "$COMPOSE"; }
T
on_instance ccc
contains "a container that can't start is replaced too" "$OUTPUT" "RESULT: went-back bbb"
set_param /order-pool/dev/backend/JWT_TOKEN_SECRET 'a$b c='

ready_only_for nothing
on_instance ccc
fails "with the old one not ready either"
equals "it says the backend is down" "$(tail -n 1 <<<"$OUTPUT")" "RESULT: down"
equals "after giving each 30 tries" "$(calls | grep -c '^curl')" "60"
# The old container is there, but not ready: "previous" is still that one.
cat > "${FAKE_DIR}/tools.sh" <<T
tool() {
  if [[ "\$*" == *" ps --format"* ]]; then echo "${URI}:bbb"; fi
  [[ "\$1" != "curl" ]] || [[ "\$(grep -c '^curl' "${FAKE_DIR}/calls.log")" -gt 1 ]]
}
T
on_instance previous
contains "rolling back then starts the last healthy one again" "$OUTPUT" "RESULT: deployed bbb"

# If the history can't be written, going back still names the right one.
mv "$HISTORY" "${HISTORY}.kept"; echo "2026-01-01T00:00:00Z other" > "$HISTORY"
ready_only_for bbb
on_instance ccc
contains "the name comes from what is restored" "$OUTPUT" "RESULT: went-back bbb"
mv "${HISTORY}.kept" "$HISTORY"

# `docker compose ps` answers with the image that's running.
cat > "${FAKE_DIR}/tools.sh" <<T
tool() { if [[ "\$*" == *" ps --format"* ]]; then echo "${URI}:bbb"; fi; [[ "\$*" != *seed-admins* ]]; }
T
: > "${FAKE_DIR}/calls.log"
BEFORE="$(cat "$COMPOSE" "$ENV_FILE")"
set_param /order-pool/dev/backend/JWT_TOKEN_SECRET 'changed'
on_instance ddd
fails "a release whose seed fails"
lacks "leaves the running container alone" "$(calls)" "up -d"
contains "and says that" "$OUTPUT" "RESULT: kept"
equals "its files too" "$(cat "$COMPOSE" "$ENV_FILE")" "$BEFORE"
equals "and leaves no copy of the settings behind" "$([[ -e "${ENV_FILE}.new" ]] && echo left)" ""

sed -i.bak 's/seed-admins/build-indexes/' "${FAKE_DIR}/tools.sh"
: > "${FAKE_DIR}/calls.log"
on_instance ddd
fails "a release whose indexes can't be built"
contains "leaves the running release alone" "$OUTPUT" "RESULT: kept"
lacks "and nothing runs after it" "$(calls)" "seed-admins"

# The very first deploy has nothing to go back to.
deployable_world
echo 'tool() { [[ "$1" != "curl" ]]; }' > "${FAKE_DIR}/tools.sh"
on_instance aaa
fails "a first deploy that isn't healthy"
equals "leaves the backend down" "$(tail -n 1 <<<"$OUTPUT")" "RESULT: down"

deployable_world
echo 'tool() { [[ "$*" != *build-indexes* ]]; }' > "${FAKE_DIR}/tools.sh"
on_instance aaa
fails "a first deploy whose indexes can't be built"
contains "doesn't claim that something still runs" "$OUTPUT" "RESULT: none"

finish
