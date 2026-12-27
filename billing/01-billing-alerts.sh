#!/usr/bin/env bash
set -Eeuo pipefail
trap 'log_error "01-billing-alerts.sh failed at line ${LINENO}"' ERR

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INFRA_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=/dev/null
source "${INFRA_ROOT}/lib/common.sh"
# shellcheck source=/dev/null
source "${INFRA_ROOT}/lib/aws-guard.sh"

ENVIRONMENT="${1:?Usage: $0 <environment>}"
# shellcheck source=/dev/null
source "${INFRA_ROOT}/config/common.env"
# shellcheck source=/dev/null
source "${INFRA_ROOT}/config/${ENVIRONMENT}.env"
check_account_region "$ENVIRONMENT"

# --- What this does: two smoke detectors for the AWS bill --------------
#   1. A monthly BUDGET (AWS Budgets): emails when this month's spending
#      passes 50%, 80% and 100% of BUDGET_MONTHLY_USD, and as soon as AWS
#      FORECASTS that the month will end above it — which is what catches
#      an environment someone forgot to destroy, weeks before the bill.
#      (AWS starts forecasting after about five weeks of usage; until then
#      only the spent amounts count.)
#   2. COST ANOMALY DETECTION: learns what each AWS service normally costs
#      here and emails a daily summary when one jumps by ANOMALY_MIN_USD
#      or more — which catches a sudden spike while still under budget.
#      (It needs about ten days of a service's history first.)
# Neither stops anything: they only send email. AWS updates billing data a
# few times a day, so expect an alert hours after the spending, not minutes.
#
# This belongs to the ACCOUNT, not to an environment: deploy.sh doesn't run
# it and destroy.sh leaves it in place, because "I thought I had destroyed
# everything" is exactly when it's needed. Run it once, and again after
# changing an amount or the address. <environment> only selects the config
# and the account check, as in every other script.
for v in BUDGET_MONTHLY_USD ANOMALY_MIN_USD; do
  [[ "${!v:-}" =~ ^[0-9]+(\.[0-9]+)?$ ]] || die "${v} must be a number of US dollars in config/common.env (got '${!v:-}')."
done

# --- Who gets the email ------------------------------------------------
# A personal address, and this repo is public: so it's kept in
# config/<env>.local.env (gitignored, next to the account pin, and already
# loaded by check_account_region), and asked for the first time.
LOCAL_FILE="${INFRA_ROOT}/config/${ENVIRONMENT}.local.env"
readonly EMAIL_PATTERN='^[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$'
if [[ -z "${BILLING_ALERT_EMAIL:-}" ]]; then
  read -r -p "Email address for billing alerts: " BILLING_ALERT_EMAIL
  [[ "$BILLING_ALERT_EMAIL" =~ $EMAIL_PATTERN ]] || die "'${BILLING_ALERT_EMAIL}' isn't an email address."
  # On a line of its own, even if the file was edited by hand and its last
  # line (the account pin) has no line break.
  [[ -z "$(tail -c 1 "$LOCAL_FILE")" ]] || echo >> "$LOCAL_FILE"
  echo "BILLING_ALERT_EMAIL=${BILLING_ALERT_EMAIL}" >> "$LOCAL_FILE"
  log_info "Saved in config/${ENVIRONMENT}.local.env (never committed) — change it there and re-run."
fi
[[ "$BILLING_ALERT_EMAIL" =~ $EMAIL_PATTERN ]] || die "BILLING_ALERT_EMAIL in config/${ENVIRONMENT}.local.env isn't an email address."

ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
# Billing is a global service whose API lives in us-east-1 only.
readonly BILLING_REGION="us-east-1"
readonly NO_ACCESS_HINT="If AWS said AccessDenied: this IAM user needs the budgets:* and ce:* permissions, and the account's root user must have turned on 'IAM user and role access to Billing information' (console: Account)."

# =====================================================================
# 1. The monthly budget
# =====================================================================
BUDGET_NAME="${PROJECT}-monthly"
# Credits and refunds are left out: with them counted, an account living on
# free credits shows $0 until the day they run out, and never warns.
BUDGET="$(jq -n --arg name "$BUDGET_NAME" --arg amount "$BUDGET_MONTHLY_USD" '{
  BudgetName: $name,
  BudgetType: "COST",
  TimeUnit: "MONTHLY",
  BudgetLimit: { Amount: $amount, Unit: "USD" },
  CostTypes: { IncludeCredit: false, IncludeRefund: false }
}')"
SUBSCRIBERS="$(jq -n --arg email "$BILLING_ALERT_EMAIL" '[{ SubscriptionType: "EMAIL", Address: $email }]')"
# AWS allows at most five per budget.
NOTIFICATIONS="$(jq -n '[["ACTUAL",50],["ACTUAL",80],["ACTUAL",100],["FORECASTED",100]]
  | map({ NotificationType: .[0], Threshold: .[1], ThresholdType: "PERCENTAGE", ComparisonOperator: "GREATER_THAN" })')"

log_info "Checking for an existing budget ${BUDGET_NAME}..."
# Listed rather than described by name: "not found" is then an empty
# answer, and a real error (no permission) still stops the script.
EXISTING="$(aws budgets describe-budgets --region "$BILLING_REGION" --account-id "$ACCOUNT_ID" \
  --query "Budgets[?BudgetName=='${BUDGET_NAME}'].BudgetName" --output text)" \
  || die "Could not read the account's budgets. ${NO_ACCESS_HINT}"

if [[ -z "$EXISTING" || "$EXISTING" == "None" ]]; then
  log_info "Creating it: \$${BUDGET_MONTHLY_USD} a month..."
  aws budgets create-budget --region "$BILLING_REGION" --account-id "$ACCOUNT_ID" \
    --budget "$BUDGET" \
    --notifications-with-subscribers "$(jq -n --argjson n "$NOTIFICATIONS" --argjson s "$SUBSCRIBERS" \
      '$n | map({ Notification: ., Subscribers: $s })')"
else
  log_info "Found it — setting it to \$${BUDGET_MONTHLY_USD} a month and its alerts to the current address..."
  aws budgets update-budget --region "$BILLING_REGION" --account-id "$ACCOUNT_ID" --new-budget "$BUDGET"
  # An alert can't be edited as a whole (level and address), so they're
  # replaced. One that has already gone off this month may email again.
  OLD="$(aws budgets describe-notifications-for-budget --region "$BILLING_REGION" --account-id "$ACCOUNT_ID" \
    --budget-name "$BUDGET_NAME" --output json)"
  while IFS= read -r notification; do
    [[ -n "$notification" ]] || continue
    aws budgets delete-notification --region "$BILLING_REGION" --account-id "$ACCOUNT_ID" \
      --budget-name "$BUDGET_NAME" --notification "$notification"
  done < <(jq -c '.Notifications // [] | .[] | {NotificationType, Threshold, ThresholdType, ComparisonOperator}' <<<"$OLD")
  while IFS= read -r notification; do
    aws budgets create-notification --region "$BILLING_REGION" --account-id "$ACCOUNT_ID" \
      --budget-name "$BUDGET_NAME" --notification "$notification" --subscribers "$SUBSCRIBERS" \
      || die "The budget is there but some of its alerts are MISSING. Re-run this script to put them back."
  done < <(jq -c '.[]' <<<"$NOTIFICATIONS")
fi
log_info "Budget ready: alerts at 50%, 80% and 100% spent, and when 100% is forecasted."

# =====================================================================
# 2. Cost Anomaly Detection
# =====================================================================
# The monitor does the watching (all services, each against its own usual
# cost); the subscription says who hears about it, and from what amount.
log_info "Checking for a cost anomaly monitor over all services..."
# Looked up by what it watches, not by name: AWS allows one such monitor
# per account and may have created it already.
MONITOR_ARN="$(aws ce get-anomaly-monitors --region "$BILLING_REGION" \
  --query "AnomalyMonitors[?MonitorDimension=='SERVICE'].MonitorArn | [0]" --output text)" \
  || die "The budget above is ready, but Cost Anomaly Detection can't be read. Cost Explorer must be opened once in the console (Billing → Cost Explorer) and needs up to a day; then re-run this. ${NO_ACCESS_HINT}"
if [[ -z "$MONITOR_ARN" || "$MONITOR_ARN" == "None" ]]; then
  log_info "Creating it..."
  MONITOR_ARN="$(aws ce create-anomaly-monitor --region "$BILLING_REGION" \
    --anomaly-monitor "MonitorName=${PROJECT}-services,MonitorType=DIMENSIONAL,MonitorDimension=SERVICE" \
    --query MonitorArn --output text)"
fi

SUBSCRIPTION_NAME="${PROJECT}-cost-anomalies"
THRESHOLD="$(jq -n --arg usd "$ANOMALY_MIN_USD" \
  '{ Dimensions: { Key: "ANOMALY_TOTAL_IMPACT_ABSOLUTE", MatchOptions: ["GREATER_THAN_OR_EQUAL"], Values: [$usd] } }')"
ANOMALY_SUBSCRIBERS="$(jq -n --arg email "$BILLING_ALERT_EMAIL" '[{ Type: "EMAIL", Address: $email }]')"
SUBSCRIPTION_ARN="$(aws ce get-anomaly-subscriptions --region "$BILLING_REGION" \
  --query "AnomalySubscriptions[?SubscriptionName=='${SUBSCRIPTION_NAME}'].SubscriptionArn | [0]" --output text)"
if [[ -z "$SUBSCRIPTION_ARN" || "$SUBSCRIPTION_ARN" == "None" ]]; then
  log_info "Creating the anomaly alert (from \$${ANOMALY_MIN_USD}, one email a day at most)..."
  # DAILY: AWS sends IMMEDIATE alerts only to SNS, not to an address.
  aws ce create-anomaly-subscription --region "$BILLING_REGION" \
    --anomaly-subscription "$(jq -n --arg name "$SUBSCRIPTION_NAME" --arg monitor "$MONITOR_ARN" \
      --argjson subscribers "$ANOMALY_SUBSCRIBERS" --argjson threshold "$THRESHOLD" '{
        SubscriptionName: $name, MonitorArnList: [$monitor], Subscribers: $subscribers,
        Frequency: "DAILY", ThresholdExpression: $threshold }')" >/dev/null
else
  log_info "The anomaly alert exists — setting its amount (\$${ANOMALY_MIN_USD}) and address..."
  aws ce update-anomaly-subscription --region "$BILLING_REGION" \
    --subscription-arn "$SUBSCRIPTION_ARN" --frequency DAILY --monitor-arn-list "$MONITOR_ARN" \
    --subscribers "$ANOMALY_SUBSCRIBERS" --threshold-expression "$THRESHOLD" >/dev/null
fi

log_info "Billing alerts are on, sent to the address in config/${ENVIRONMENT}.local.env."
log_info "Verify manually:  aws budgets describe-budgets --account-id ${ACCOUNT_ID} --region ${BILLING_REGION}"
