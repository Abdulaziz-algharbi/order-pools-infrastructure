#!/usr/bin/env bash
# Sourced by every test/offline/*.test.sh.
#
# Each test gets a "world": a throwaway copy of this repo, in which the
# REAL scripts run with fake commands first on PATH. Nothing can reach
# AWS: there are no credentials, and `aws` is test/offline/bin/aws. The
# copy holds only files git would commit, so your real config/*.secrets.env
# and *.local.env are never read or changed.
# Git exports GIT_DIR and friends to its hooks; with them set, the tests'
# own `git` commands would act on YOUR repository.
# shellcheck disable=SC2046
unset $(git rev-parse --local-env-vars)
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# The scripts must work with macOS's bash 3.2 (see lib/common.sh), which
# is what /bin/bash is on a Mac.
BASH_UNDER_TEST="${BASH_UNDER_TEST:-/bin/bash}"
FAILED=0
TESTS=0
WORLDS="$(mktemp -d)"
trap 'rm -rf "$WORLDS"' EXIT

# new_world [fresh|existing]
new_world() {
  WORLD="$(mktemp -d "${WORLDS}/w.XXXXXX")"
  # The path with links resolved: `pwd` inside the scripts prints it.
  WORLD="$(cd "$WORLD" && pwd -P)"
  export FAKE_MODE="${1:-fresh}" FAKE_DIR="${WORLD}/fake" FAKE_ROOT="${WORLD}/repo"
  mkdir -p "${FAKE_DIR}/ssm" "${WORLD}/bin" "$FAKE_ROOT" "${WORLD}/home"
  (cd "$REPO" && git ls-files -co --exclude-standard | while IFS= read -r f; do
    [[ -f "$f" ]] && printf '%s\n' "$f"
  done | tar -cf - -T -) | tar -xf - -C "$FAKE_ROOT"
  [[ -f "${FAKE_ROOT}/lib/common.sh" ]] || { echo "Could not copy the repo to ${FAKE_ROOT}" >&2; exit 1; }
  cp "${REPO}/test/offline/bin/aws" "${WORLD}/bin/aws"
  local name
  for name in docker gh curl npm sleep flock ssh wget dig nc; do
    cp "${REPO}/test/offline/bin/tool" "${WORLD}/bin/${name}"
  done
  # The deploy script runs on Ubuntu, which has tac; macOS doesn't.
  command -v tac >/dev/null || { printf '#!/bin/sh\nexec tail -r\n' > "${WORLD}/bin/tac"; }
  # `#!/usr/bin/env bash` in the scripts must find the bash under test.
  ln -s "$BASH_UNDER_TEST" "${WORLD}/bin/bash"
  chmod +x "${WORLD}/bin/"*
  : > "${FAKE_DIR}/calls.log"
}

# use_state — the resource IDs deploy.sh would have recorded.
use_state() {
  local pair
  for pair in \
    network/vpc-id=vpc-0fake network/public-subnet-1-id=subnet-1fake network/public-subnet-2-id=subnet-2fake \
    network/igw-id=igw-0fake network/public-route-table-id=rtb-0fake \
    security/alb-sg-id=sg-alb security/backend-sg-id=sg-backend \
    iam/ec2-instance-profile-name=order-pool-dev-ec2-profile \
    backend/instance-id=i-0fake backend/target-group-arn=arn:aws:elasticloadbalancing:eu-north-1:111122223333:targetgroup/order-pool-dev-tg/1a backend/alb-arn=arn:aws:elasticloadbalancing:eu-north-1:111122223333:loadbalancer/app/order-pool-dev-alb/2b \
    backend/alb-dns-name=alb.fake.amazonaws.com backend/distribution-id=EAPIFAKE backend/distribution-domain-name=dapi.cloudfront.net \
    backend/ecr-repository-name=order-pool-dev-backend \
    backend/ecr-repository-uri=111122223333.dkr.ecr.eu-north-1.amazonaws.com/order-pool-dev-backend \
    backend/log-group-name=/order-pool/dev/backend \
    dns-tls/hosted-zone-id=ZFAKE dns-tls/backend-cert-arn=arn:cert/backend dns-tls/backend-cloudfront-cert-arn=arn:cert/api-cdn dns-tls/frontend-cert-arn=arn:cert/frontend \
    frontend/bucket-name=order-pool-dev-frontend frontend/distribution-id=EDISTFAKE \
    frontend/distribution-domain-name=dfake.cloudfront.net frontend/headers-policy-id=HFAKE; do
    set_param "/order-pool/dev/state/${pair%%=*}" "${pair#*=}"
  done
}
set_param() { printf '%s' "$2" > "${FAKE_DIR}/ssm/$(printf '%s' "$1" | tr '/' '|')"; }
get_param() { cat "${FAKE_DIR}/ssm/$(printf '%s' "$1" | tr '/' '|')" 2>/dev/null; }

# The secrets file as someone would fill in the template.
JWT_LINES=$'JWT_TOKEN_SECRET=an-access-secret-of-32-characters\nJWT_REFRESH_TOKEN_SECRET=a-refresh-secret-of-32-characters\n'
fill_in_secrets() {
  { grep -vE '^JWT_(REFRESH_)?TOKEN_SECRET=' "${FAKE_ROOT}/config/dev.secrets.env.example"; printf '%s' "$JWT_LINES"; } \
    > "${FAKE_ROOT}/config/dev.secrets.env"
}

# run SCRIPT [ARGS...] — runs a script of the world's repo. Afterwards
# STATUS is its exit code and OUTPUT what it printed. ANSWERS is what gets
# typed at its prompts.
run() {
  local script="$1"; shift
  OUTPUT="$(cd "$FAKE_ROOT" && printf '%s\n' "${ANSWERS:-}" | env -i \
    PATH="${WORLD}/bin:${PATH}" HOME="${WORLD}/home" TMPDIR="$WORLD" LC_ALL=C \
    FAKE_MODE="$FAKE_MODE" FAKE_DIR="$FAKE_DIR" FAKE_ROOT="$FAKE_ROOT" \
    AWS_EC2_METADATA_DISABLED=true AWS_CONFIG_FILE=/dev/null AWS_SHARED_CREDENTIALS_FILE=/dev/null \
    "$BASH_UNDER_TEST" "$script" "$@" 2>&1)"
  STATUS=$?
}
calls() { cat "${FAKE_DIR}/calls.log"; }

# --- assertions: each prints one line and counts ---
ok() { TESTS=$((TESTS + 1)); echo "  ok    $1"; }
not_ok() {
  TESTS=$((TESTS + 1)); FAILED=$((FAILED + 1)); echo "  FAIL  $1"
  shift; [[ $# -gt 0 ]] && printf '%s\n' "$@" | tail -n 25 | sed 's/^/        /'
  return 0
}
equals() { if [[ "$2" == "$3" ]]; then ok "$1"; else not_ok "$1" "expected: $3" "got:      $2"; fi; }
contains() { if [[ "$2" == *"$3"* ]]; then ok "$1"; else not_ok "$1" "expected to find: $3" "in:" "$2"; fi; }
lacks() { if [[ "$2" != *"$3"* ]]; then ok "$1"; else not_ok "$1" "should not contain: $3"; fi; }
succeeds() { if [[ "$STATUS" -eq 0 ]]; then ok "$1"; else not_ok "$1" "exit code ${STATUS}" "$OUTPUT"; fi; }
fails() { if [[ "$STATUS" -ne 0 ]]; then ok "$1"; else not_ok "$1" "it succeeded" "$OUTPUT"; fi; }
all_answered() {
  if [[ -f "${FAKE_DIR}/unanswered" ]]; then not_ok "$1: the fake aws knew every call" "$(cat "${FAKE_DIR}/unanswered")"
  else ok "$1: the fake aws knew every call"; fi
}

# matches_snapshot NAME — the calls made so far against
# snapshots/NAME.txt. UPDATE_SNAPSHOTS=1 rewrites it: read the git diff
# afterwards, it IS the change in what the scripts do to AWS.
#   matches_snapshot NAME FILE   compares FILE instead (without its times).
matches_snapshot() {
  local expected="${REPO}/test/offline/snapshots/$1.txt" difference actual="${WORLD}/actual"
  if [[ $# -gt 1 ]]; then
    sed -E -e "s|${WORLD}|<world>|g" -e 's/api-[0-9]{14}-/api-<time>-/' "$2" > "$actual"
  else calls > "$actual"; fi
  if [[ "${UPDATE_SNAPSHOTS:-}" == "1" ]]; then cp "$actual" "$expected"; ok "$1: snapshot written"; return; fi
  if difference="$(diff "$expected" "$actual")"; then ok "$1: same as the snapshot"
  else not_ok "$1: changed (UPDATE_SNAPSHOTS=1 if intended)" "$difference"; fi
}

finish() { echo "  ${TESTS} checks, ${FAILED} failed"; [[ "$FAILED" -eq 0 ]]; exit; }
