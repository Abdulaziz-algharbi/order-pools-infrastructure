#!/usr/bin/env bash
USAGE="<environment> [--check]"
# shellcheck source=lib/init.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/init.sh"

# --check: only read the file and say what is wrong with it. deploy.sh does
# that first, before spending twenty minutes building the environment.
CHECK_ONLY="${2:-}"
[[ -z "$CHECK_ONLY" || "$CHECK_ONLY" == "--check" ]] || die "Unknown option '${CHECK_ONLY}'."

SECRETS_FILE="${INFRA_ROOT}/config/${ENVIRONMENT}.secrets.env"
[[ -f "$SECRETS_FILE" ]] || die "Missing ${SECRETS_FILE}. Copy config/${ENVIRONMENT}.secrets.env.example to that path and fill in real values first (it's gitignored — never commit it)."

# --- Why Parameter Store, and why every value as SecureString ---------
# These become the backend's environment variables in production
# (order-pools-backend/.env.example is exactly what this file mirrors).
# Pushing them as SecureString means they're encrypted at rest with the
# AWS-managed `alias/aws/ssm` key, and readable only by a caller with
# ssm:GetParameter — which, on the EC2 side, is exactly and only the
# scoped policy iam/01-ec2-instance-role.sh attached to this instance's
# role. Nothing is ever written into a script or compose file committed
# to git, or into a Docker image layer.
PREFIX="/${PROJECT}/${ENVIRONMENT}/backend/"

# --- 1. Read the whole file before changing anything -------------------
# Split at the FIRST "=" by hand. `IFS='=' read -r key value` looks the
# same but drops an "=" at the very end of a value, where base64 secrets
# have one. `|| [[ -n "$line" ]]` keeps a last line without a line break.
SEEN=()
KEYS=()
VALUES=()
LINE_NUMBER=0
while IFS= read -r line || [[ -n "$line" ]]; do
  LINE_NUMBER=$((LINE_NUMBER + 1))
  line="${line%$'\r'}" # a file saved with Windows line endings
  [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
  # Only the line's number is shown: the line itself may hold a secret.
  [[ "$line" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]] \
    || die "Line ${LINE_NUMBER} of ${SECRETS_FILE} isn't KEY=VALUE (no spaces around the key). Nothing was changed."
  key="${line%%=*}"
  value="${line#*=}"
  for known in ${SEEN[@]+"${SEEN[@]}"}; do
    [[ "$known" != "$key" ]] || die "${key} is in ${SECRETS_FILE} twice. Nothing was changed."
  done
  SEEN+=("$key")
  # A key left blank (e.g. an optional SMTP_* one) means "not set".
  [[ -n "$value" ]] || { log_warn "${key} has no value — not set."; continue; }
  # The AWS CLI would send the content of that file instead.
  [[ "$value" != file://* && "$value" != fileb://* ]] \
    || die "${key} in ${SECRETS_FILE} starts with file://, which the AWS CLI can't send as text. Nothing was changed."
  KEYS+=("$key")
  VALUES+=("$value")
done < "$SECRETS_FILE"
[[ ${#KEYS[@]} -gt 0 ]] || die "${SECRETS_FILE} sets nothing. Nothing was changed."

# --- 2. Each environment its own APP_MODE ------------------------------
# The backend keeps its images in one Cloudinary folder per APP_MODE and
# regularly deletes those its own database doesn't refer to. Two
# environments with the same mode would delete each other's images: so
# prod is PROD and dev is STAGING. (A third environment needs a mode of its
# own in the backend first.)
if [[ "$ENVIRONMENT" == "prod" ]]; then EXPECTED_MODE="PROD"; else EXPECTED_MODE="STAGING"; fi
MODE=""
for i in "${!KEYS[@]}"; do
  [[ "${KEYS[$i]}" == "APP_MODE" ]] && MODE="${VALUES[$i]}"
done
[[ "$MODE" == "$EXPECTED_MODE" ]] \
  || die "APP_MODE must be exactly ${EXPECTED_MODE} for '${ENVIRONMENT}', without quotes or spaces (it is '${MODE:-not set}'). In ${SECRETS_FILE}, set APP_MODE=${EXPECTED_MODE} and call the database setting ${EXPECTED_MODE}_MONGO_URI (its value stays the same). Nothing was changed."

# --- 3. Login secrets the backend will accept --------------------------
# The backend refuses to start with weaker ones (its config.schema.ts):
# better to hear it now than after building the environment.
setting() {
  local i
  for i in "${!KEYS[@]}"; do
    if [[ "${KEYS[$i]}" == "$1" ]]; then printf '%s' "${VALUES[$i]}"; fi
  done
}
for key in JWT_TOKEN_SECRET JWT_REFRESH_TOKEN_SECRET; do
  value="$(setting "$key")"
  [[ ${#value} -ge 32 ]] \
    || die "${key} in ${SECRETS_FILE} must be at least 32 characters. Make one with: openssl rand -hex 32. Nothing was changed."
done
[[ "$(setting JWT_TOKEN_SECRET)" != "$(setting JWT_REFRESH_TOKEN_SECRET)" ]] \
  || die "JWT_TOKEN_SECRET and JWT_REFRESH_TOKEN_SECRET in ${SECRETS_FILE} must differ. Make a new one with: openssl rand -hex 32. Nothing was changed."

if [[ "$CHECK_ONLY" == "--check" ]]; then
  log_info "${SECRETS_FILE} looks right (${#KEYS[@]} settings)."
  exit 0
fi

# --- 4. Send every value -----------------------------------------------
log_info "Pushing ${SECRETS_FILE} into SSM Parameter Store under ${PREFIX}..."
for i in "${!KEYS[@]}"; do
  # --value=...: as a separate word, a value starting with "-" would be
  # taken for an option.
  aws ssm put-parameter \
    --name "${PREFIX}${KEYS[$i]}" \
    --type SecureString \
    --value="${VALUES[$i]}" \
    --overwrite \
    --output json >/dev/null
done
log_info "Pushed ${#KEYS[@]} parameters."

# --- 5. Remove what the file no longer sets ----------------------------
# A deploy hands the app everything under this path, so a setting taken
# out of the file (or left blank) must go here too, or it would stay in
# force with nothing on this machine saying so.
STORED="$(aws ssm get-parameters-by-path --path "$PREFIX" --output json | jq -r '.Parameters[].Name')"
while IFS= read -r name; do
  [[ -n "$name" ]] || continue
  WANTED="false"
  for key in "${KEYS[@]}"; do
    [[ "$name" == "${PREFIX}${key}" ]] && WANTED="true"
  done
  [[ "$WANTED" == "true" ]] && continue
  log_warn "Removing ${name#"$PREFIX"}: ${SECRETS_FILE} doesn't set it any more."
  aws ssm delete-parameter --name "$name"
done <<<"$STORED"

log_info "Verify manually (names only, never prints values):"
log_info "  aws ssm get-parameters-by-path --path /${PROJECT}/${ENVIRONMENT}/backend/ --query 'Parameters[].Name'"
log_info "Next: backend/deploy-backend.sh reads these back (WithDecryption) on every deploy."
