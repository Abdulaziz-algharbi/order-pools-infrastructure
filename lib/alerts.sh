#!/usr/bin/env bash
# The alarms' names, and who gets them and the billing alerts. Only ever
# `source`d.

# Created by backend/07-alarms.sh, read by status.sh, deleted by destroy.sh.
# shellcheck disable=SC2034 # read by the scripts that source this
ALARM_NAMES=("${PROJECT}-${ENVIRONMENT}-app-down" "${PROJECT}-${ENVIRONMENT}-needs-attention"
  "${PROJECT}-${ENVIRONMENT}-many-errors" "${PROJECT}-${ENVIRONMENT}-reconciler-silent")

# A personal address, and this repo is public: so it's kept in
# config/<env>.local.env (gitignored, next to the account pin, and already
# loaded by check_account_region), and asked for the first time.

# require_alert_email — sets ALERT_EMAIL, asking for it if it isn't saved.
require_alert_email() {
  local file="${INFRA_ROOT}/config/${ENVIRONMENT}.local.env"
  local pattern='^[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$'
  if [[ -z "${ALERT_EMAIL:-}" ]]; then
    read -r -p "Email address for alarms and billing alerts: " ALERT_EMAIL
    [[ "$ALERT_EMAIL" =~ $pattern ]] || die "'${ALERT_EMAIL}' isn't an email address."
    # On a line of its own, even if the file was edited by hand and its last
    # line (the account pin) has no line break.
    [[ -z "$(tail -c 1 "$file")" ]] || echo >> "$file"
    echo "ALERT_EMAIL=${ALERT_EMAIL}" >> "$file"
    log_info "Saved in config/${ENVIRONMENT}.local.env (never committed). To change it: edit it there and re-run; the old address keeps getting alarms until it unsubscribes (a link in each email)."
  fi
  [[ "$ALERT_EMAIL" =~ $pattern ]] || die "ALERT_EMAIL in config/${ENVIRONMENT}.local.env isn't an email address."
}
