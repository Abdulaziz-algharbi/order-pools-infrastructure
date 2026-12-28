#!/usr/bin/env bash
# shellcheck source=lib/init.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/init.sh"
# shellcheck source=lib/alerts.sh
source "${INFRA_ROOT}/lib/alerts.sh"

# --- What this does: four smoke detectors for the backend --------------
# Each sends an email when it goes off. The first and last also send one
# when it's over; the other two count log lines, and a quiet log doesn't
# mean that anyone fixed what was logged.
#   app-down            the load balancer has no healthy backend
#   needs-attention     the backend logged something only a person can fix:
#                       a line with needsAttention (an event it gave up on,
#                       missing indexes, a crash)
#   many-errors         ALARM_ERRORS or more errors within five minutes
#   reconciler-silent   no payment check has finished for half an hour. It
#                       runs every few minutes and is what completes
#                       payments and refunds nobody told us about, so its
#                       silence is the alarm.
# An email goes out when an alarm CHANGES, not every minute it lasts.
#
# How a log line becomes an alarm: a metric filter on the log group counts
# the lines that match, and an alarm watches that number. The filters read
# the backend's JSON log (order-pools-backend's src/logger/logger.ts), so
# they need APP_MODE STAGING or PROD, and the words below must stay the
# ones it writes.
#
# Free at this size (CloudWatch's free tier covers 10 alarms and 10 custom
# metrics a month). Re-running applies every value again.
require_alert_email
[[ "${ALARM_ERRORS:-}" =~ ^[1-9][0-9]*$ ]] || die "ALARM_ERRORS must be a whole number in config/common.env (got '${ALARM_ERRORS:-}')."

LOG_GROUP_NAME="$(get_output "$ENVIRONMENT" backend/log-group-name)"
TG_ARN="$(get_output "$ENVIRONMENT" backend/target-group-arn)"
ALB_ARN="$(get_output "$ENVIRONMENT" backend/alb-arn)"
for v in LOG_GROUP_NAME TG_ARN ALB_ARN; do
  [[ -n "${!v}" && "${!v}" != "None" ]] || die "${v} missing — run backend/03-target-group.sh, 04-alb.sh and 06-log-group.sh first."
done
PREFIX="${PROJECT}-${ENVIRONMENT}"
NAMESPACE="${PREFIX}-backend"

# =====================================================================
# 1. Who is told: an SNS topic with one email subscription
# =====================================================================
# Creating a topic that exists returns the existing one. destroy.sh leaves
# it (it's free), so the address stays confirmed across rebuilds.
TOPIC_ARN="$(aws sns create-topic --name "${PREFIX}-alarms" \
  --tags "Key=Project,Value=${PROJECT}" "Key=ManagedBy,Value=${TAG_MANAGED_BY}" \
  --query 'TopicArn' --output text)"
SUBSCRIPTION="$(aws sns list-subscriptions-by-topic --topic-arn "$TOPIC_ARN" \
  --query "Subscriptions[?Endpoint=='${ALERT_EMAIL}' && starts_with(SubscriptionArn, 'arn:')].SubscriptionArn | [0]" --output text)"
# Only a confirmed subscription has an ARN; otherwise that field says
# PendingConfirmation, or Deleted for a few days after an unsubscribe.
# Asking again sends a new confirmation email.
if [[ -z "$SUBSCRIPTION" || "$SUBSCRIPTION" == "None" ]]; then
  aws sns subscribe --topic-arn "$TOPIC_ARN" --protocol email --notification-endpoint "$ALERT_EMAIL" >/dev/null
  SUBSCRIPTION="PendingConfirmation"
fi

# =====================================================================
# 2. The numbers read from the log
# =====================================================================
# count_lines NAME PATTERN — a metric that is 1 for every matching line.
count_lines() {
  aws logs put-metric-filter --log-group-name "$LOG_GROUP_NAME" --filter-name "$1" --filter-pattern "$2" \
    --metric-transformations "metricName=$1,metricNamespace=${NAMESPACE},metricValue=1"
}
count_lines errors '{ $.level = "error" }'
count_lines needs-attention '{ $.meta.needsAttention IS TRUE }'
count_lines reconciler-runs '{ $.message = "Payment reconciler run finished" }'

# =====================================================================
# 3. The alarms
# =====================================================================
# alarm NAME DESCRIPTION OPTION... — creates it, or replaces its settings.
alarm() {
  local name="$1" description="$2"; shift 2
  aws cloudwatch put-metric-alarm --alarm-name "${PREFIX}-${name}" --alarm-description "$description" \
    --alarm-actions "$TOPIC_ARN" "$@"
}
# lines_per METRIC SECONDS — how many matching lines each period had, with
# a 0 for a period without any. Without that 0 a silent period is "missing"
# rather than zero, and CloudWatch goes on judging by the older periods it
# still has: late to notice silence, and late to notice that it's over.
lines_per() {
  jq -cn --arg namespace "$NAMESPACE" --arg metric "$1" --argjson period "$2" '[
    { Id: "found", ReturnData: false,
      MetricStat: { Metric: { Namespace: $namespace, MetricName: $metric }, Period: $period, Stat: "Sum" } },
    { Id: "lines", ReturnData: true, Expression: "FILL(found, 0)", Label: $metric }
  ]'
}
LOGS="Read them: aws logs tail ${LOG_GROUP_NAME} --since 1h"

# "loadbalancer/app/x/1" and "targetgroup/y/2" are the ends of the ARNs.
alarm app-down "The load balancer has had no healthy backend for 3 minutes. ./status.sh ${ENVIRONMENT} shows more." \
  --ok-actions "$TOPIC_ARN" \
  --namespace AWS/ApplicationELB --metric-name HealthyHostCount --statistic Maximum \
  --dimensions "Name=LoadBalancer,Value=${ALB_ARN#*:loadbalancer/}" "Name=TargetGroup,Value=${TG_ARN##*:}" \
  --period 60 --evaluation-periods 3 --comparison-operator LessThanThreshold --threshold 1 \
  --treat-missing-data breaching
alarm needs-attention "The backend logged something only a person can fix. ${LOGS} --filter-pattern '{ \$.meta.needsAttention IS TRUE }'" \
  --metrics "$(lines_per needs-attention 300)" \
  --evaluation-periods 1 --comparison-operator GreaterThanOrEqualToThreshold --threshold 1 \
  --treat-missing-data notBreaching
alarm many-errors "${ALARM_ERRORS} or more errors in the backend's log within 5 minutes. ${LOGS} --filter-pattern '{ \$.level = \"error\" }'" \
  --metrics "$(lines_per errors 300)" \
  --evaluation-periods 1 --comparison-operator GreaterThanOrEqualToThreshold --threshold "$ALARM_ERRORS" \
  --treat-missing-data notBreaching
alarm reconciler-silent "No payment check has finished for 30 minutes: payments and refunds aren't being completed. ${LOGS}" \
  --ok-actions "$TOPIC_ARN" \
  --metrics "$(lines_per reconciler-runs 900)" \
  --evaluation-periods 2 --comparison-operator LessThanThreshold --threshold 1 \
  --treat-missing-data breaching

log_info "Alarms ready: app-down, needs-attention, many-errors, reconciler-silent."
if [[ "$SUBSCRIPTION" == "PendingConfirmation" ]]; then
  log_warn "Nothing is sent until ${ALERT_EMAIL} clicks the link in the email \"AWS Notification - Subscription Confirmation\"."
fi
log_info "Until the app is deployed, app-down and reconciler-silent go off: expect two emails, and two more when it's up."
