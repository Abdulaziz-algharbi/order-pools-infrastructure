#!/usr/bin/env bash
# backend/env-to-ssm.sh: the secrets file -> SSM Parameter Store.
source "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"
P=/order-pool/dev/backend

new_world fresh
cat > "${FAKE_ROOT}/config/dev.secrets.env" <<'S'
# a comment
PORT=8000

PROD_MONGO_URI=mongodb+srv://u:p$w@host/db?appName=X&w=majority
SMTP_FROM=Order Pool <no-reply@example.com>
SMTP_REPLY_TO=
S
run backend/env-to-ssm.sh dev
succeeds "env-to-ssm.sh"
all_answered "env-to-ssm.sh"
matches_snapshot settings
equals "a value with =, & , \$ and ? inside arrives whole" "$(get_param $P/PROD_MONGO_URI)" 'mongodb+srv://u:p$w@host/db?appName=X&w=majority'
equals "so does one with spaces and < >" "$(get_param $P/SMTP_FROM)" "Order Pool <no-reply@example.com>"
equals "a key left blank isn't sent" "$(get_param $P/SMTP_REPLY_TO)" ""
equals "every value is encrypted" "$(calls | grep "put-parameter.*$P/" | grep -vc SecureString)" "0"
lacks "no value is printed" "$OUTPUT" 'p$w'

new_world fresh
run backend/env-to-ssm.sh dev
fails "without a secrets file it stops"
contains "and says which file to create" "$OUTPUT" "dev.secrets.env.example"

finish
