#!/usr/bin/env bash
# backend/env-to-ssm.sh: the secrets file -> SSM Parameter Store.
source "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"
P=/order-pool/dev/backend

new_world fresh
cat > "${FAKE_ROOT}/config/dev.secrets.env" <<'S'
# a comment
APP_MODE=STAGING
PORT=8000

STAGING_MONGO_URI=mongodb+srv://u:p$w@host/db?appName=X&w=majority
SMTP_FROM=Order Pool <no-reply@example.com>
SMTP_REPLY_TO=
S
printf '%s' "$JWT_LINES" >> "${FAKE_ROOT}/config/dev.secrets.env"
run backend/env-to-ssm.sh dev
succeeds "env-to-ssm.sh"
all_answered "env-to-ssm.sh"
matches_snapshot settings
equals "a value with =, & , \$ and ? inside arrives whole" "$(get_param $P/STAGING_MONGO_URI)" 'mongodb+srv://u:p$w@host/db?appName=X&w=majority'
equals "so does one with spaces and < >" "$(get_param $P/SMTP_FROM)" "Order Pool <no-reply@example.com>"
equals "a key left blank isn't sent" "$(get_param $P/SMTP_REPLY_TO)" ""
equals "every value is encrypted" "$(calls | grep "put-parameter.*$P/" | grep -vc SecureString)" "0"
lacks "no value is printed" "$OUTPUT" 'p$w'

# secrets TEXT — writes the secrets file exactly as given.
secrets() { printf '%s' "$1" > "${FAKE_ROOT}/config/dev.secrets.env"; }

new_world fresh
secrets "$JWT_LINES"$'APP_MODE=STAGING\r\nONE=abc=\r\nTWO=abc==\nTHREE= spaces around \nDASH=-abc\nLAST=no line break'
run backend/env-to-ssm.sh dev
succeeds "values that are easy to damage"
equals "one = at the end is kept" "$(get_param $P/ONE)" "abc="
equals "so are two" "$(get_param $P/TWO)" "abc=="
equals "a Windows line ending isn't part of the value" "$(get_param $P/APP_MODE)" "STAGING"
equals "a value may start with a dash" "$(get_param $P/DASH)" "-abc"
equals "and spaces" "$(get_param $P/THREE)" " spaces around "
equals "the last line counts without a line break" "$(get_param $P/LAST)" "no line break"

new_world fresh
set_param $P/KEPT old
set_param $P/KEPT_LONGER old
set_param $P/BLANKED old
set_param /order-pool/dev/state/backend/instance-id i-0fake
secrets "$JWT_LINES"$'APP_MODE=STAGING\nKEPT=new\nBLANKED=\n'
run backend/env-to-ssm.sh dev
succeeds "settings taken out of the file"
equals "leave AWS too, and nothing else does" "$(ls "${FAKE_DIR}/ssm" | tr '|' '/' | tr '\n' ' ')" \
  "$P/APP_MODE $P/JWT_REFRESH_TOKEN_SECRET $P/JWT_TOKEN_SECRET $P/KEPT /order-pool/dev/state/backend/instance-id "
contains "and it says which" "$OUTPUT" "Removing KEPT_LONGER"

# refused TEXT WHY MESSAGE — a file that is refused before any change.
refused() {
  new_world fresh
  set_param $P/OLD old
  secrets "$1"
  run backend/env-to-ssm.sh dev
  fails "$2 is refused"
  contains "$2: it says why" "$OUTPUT" "$3"
  lacks "$2: no value is shown" "$OUTPUT" "hidden"
  equals "$2: nothing changed" "$(calls | grep -cE 'put-parameter|delete-parameter')" "0"
}
refused $'APP_MODE=PROD\n' "APP_MODE=PROD in dev" "APP_MODE=STAGING"
refused $'APP_MODE="STAGING"\n' "APP_MODE in quotes" "without quotes"
refused $'A=1\n' "no APP_MODE at all" "not set"
refused $'A=file:///etc/hosts\n' "a value the CLI would read from a file" "starts with file://"
refused $'A=1\nA=\n' "a key set twice, once blank" "A is in"
refused $'A=1\nhidden line\n' "a line that isn't KEY=VALUE" "Line 2"
refused $'A=hidden1\nA=hidden2\n' "a key set twice" "A is in"
LONG=hidden-hidden-hidden-hidden-hidden
refused $'APP_MODE=STAGING\n' "a file without login secrets" "JWT_TOKEN_SECRET in"
refused $'APP_MODE=STAGING\nJWT_TOKEN_SECRET=hidden\nJWT_REFRESH_TOKEN_SECRET='"$LONG" "a short login secret" "at least 32"
refused $'APP_MODE=STAGING\nJWT_TOKEN_SECRET='"$LONG"$'\nJWT_REFRESH_TOKEN_SECRET=hidden' "a short refresh secret" "JWT_REFRESH_TOKEN_SECRET in"
refused $'APP_MODE=STAGING\nJWT_TOKEN_SECRET='"$LONG"$'\nJWT_REFRESH_TOKEN_SECRET='"$LONG" "the same secret twice" "must differ"
refused $'# nothing\n' "an empty file" "sets nothing"

new_world fresh
echo "AWS_REGION=eu-north-1" > "${FAKE_ROOT}/config/prod.env"
printf 'APP_MODE=PROD\n%s' "$JWT_LINES" > "${FAKE_ROOT}/config/prod.secrets.env"
run backend/env-to-ssm.sh prod
succeeds "APP_MODE=PROD in prod"
printf 'APP_MODE=STAGING\n' > "${FAKE_ROOT}/config/prod.secrets.env"
run backend/env-to-ssm.sh prod
fails "dev's mode in prod"

new_world fresh
set_param $P/OLD old
secrets "$JWT_LINES"$'APP_MODE=STAGING\n'
run backend/env-to-ssm.sh dev --check
succeeds "--check on a good file"
equals "sends and removes nothing" "$(calls | grep -cE 'put-parameter|delete-parameter')" "0"

# If AWS can't list what's stored, that isn't "nothing to remove".
echo 'override() { [[ "$CALL" == "ssm get-parameters-by-path" ]] && exit 254; return 1; }' > "${FAKE_DIR}/override.sh"
run backend/env-to-ssm.sh dev
fails "a failed listing stops it"

new_world fresh
secrets $'APP_MODE=PROD\n'
run ./deploy.sh dev
fails "deploy.sh with a settings file that's wrong"
equals "stops before building anything" "$(calls | grep -vc 'sts get-caller-identity')" "0"

new_world fresh
fill_in_secrets
run backend/env-to-ssm.sh dev
succeeds "the template itself has the right shape"

# The template must know every setting the backend has. Needs the backend
# next to this repo, so CI (which only has this one) skips it.
BACKEND_EXAMPLE="${REPO}/../order-pools-backend/.env.example"
if [[ -f "$BACKEND_EXAMPLE" ]]; then
  settings() { sed -nE 's/^(# )?([A-Z][A-Z0-9_]+)=.*/\2/p' "$1" | sort -u; }
  # Not for a deployed dev: other modes' databases; the image sets LOG_TO_FILES,
  # and deploy-remote.sh.tmpl TRUSTED_PROXIES.
  equals "the template lists every setting in the backend's .env.example" \
    "$(comm -13 <(settings "${REPO}/config/dev.secrets.env.example") \
      <(settings "$BACKEND_EXAMPLE" | grep -vxE 'DEV_MONGO_URI|PROD_MONGO_URI|LOG_TO_FILES|TRUSTED_PROXIES'))" ""
else
  echo "  skip  comparing with the backend's .env.example (not checked out here)"
fi

new_world fresh
run backend/env-to-ssm.sh dev
fails "without a secrets file it stops"
contains "and says which file to create" "$OUTPUT" "dev.secrets.env.example"

finish
