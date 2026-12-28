#!/usr/bin/env bash
# shellcheck source=lib/init.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/init.sh"

SUBNET_1_ID="$(get_output "$ENVIRONMENT" network/public-subnet-1-id)"
SUBNET_2_ID="$(get_output "$ENVIRONMENT" network/public-subnet-2-id)"
ALB_SG_ID="$(get_output "$ENVIRONMENT" security/alb-sg-id)"
TG_ARN="$(get_output "$ENVIRONMENT" backend/target-group-arn)"
CERT_ARN="$(get_output "$ENVIRONMENT" dns-tls/backend-cert-arn)"
for v in SUBNET_1_ID SUBNET_2_ID ALB_SG_ID TG_ARN CERT_ARN; do
  [[ -n "${!v}" && "${!v}" != "None" ]] || die "${v} missing — run network/, security/, backend/03-target-group.sh and dns-tls/01-acm-backend.sh first."
done

ALB_NAME="${PROJECT}-${ENVIRONMENT}-backend-alb"

log_info "Checking for an existing ALB ${ALB_NAME}..."
ALB_ARN="$(aws elbv2 describe-load-balancers --names "$ALB_NAME" \
  --query 'LoadBalancers[0].LoadBalancerArn' --output text 2>/dev/null || true)"

if [[ -n "$ALB_ARN" && "$ALB_ARN" != "None" ]]; then
  log_info "Found existing ALB: ${ALB_ARN} — reusing it."
else
  log_info "Creating internet-facing ALB ${ALB_NAME} across both public subnets..."
  # internet-facing because CloudFront reaches it over the internet; the
  # security group lets nobody else in.
  ALB_ARN="$(aws elbv2 create-load-balancer \
    --name "$ALB_NAME" \
    --type application \
    --scheme internet-facing \
    --subnets "$SUBNET_1_ID" "$SUBNET_2_ID" \
    --security-groups "$ALB_SG_ID" \
    --tags "Key=Project,Value=${PROJECT}" "Key=Environment,Value=${ENVIRONMENT}" "Key=ManagedBy,Value=${TAG_MANAGED_BY}" \
    --query 'LoadBalancers[0].LoadBalancerArn' --output text)"
fi
log_info "Waiting for the ALB to become active..."
aws elbv2 wait load-balancer-available --load-balancer-arns "$ALB_ARN"

ALB_DNS_NAME="$(aws elbv2 describe-load-balancers --load-balancer-arns "$ALB_ARN" --query 'LoadBalancers[0].DNSName' --output text)"

# ELBSecurityPolicy-TLS13-1-2-2021-06: TLS 1.3 and 1.2, without the older,
# weaker ciphers.
LISTENER=(--protocol HTTPS --port 443
  --certificates "CertificateArn=${CERT_ARN}"
  --ssl-policy ELBSecurityPolicy-TLS13-1-2-2021-06
  --default-actions "Type=forward,TargetGroupArn=${TG_ARN}")
LISTENER_ARN="$(aws elbv2 describe-listeners --load-balancer-arn "$ALB_ARN" \
  --query "Listeners[?Port==\`443\`].ListenerArn | [0]" --output text)"
if [[ -z "$LISTENER_ARN" || "$LISTENER_ARN" == "None" ]]; then
  log_info "Creating the HTTPS:443 listener (forwards to the target group)..."
  aws elbv2 create-listener --load-balancer-arn "$ALB_ARN" "${LISTENER[@]}" >/dev/null
else
  # Also when the certificate or the target group was replaced.
  log_info "Applying the HTTPS:443 listener's settings..."
  aws elbv2 modify-listener --listener-arn "$LISTENER_ARN" "${LISTENER[@]}" >/dev/null
fi

# No listener on 80: CloudFront sends http:// visitors to https://.

put_output "$ENVIRONMENT" "backend/alb-arn" "$ALB_ARN"
put_output "$ENVIRONMENT" "backend/alb-dns-name" "$ALB_DNS_NAME"

log_info "ALB ready: ${ALB_DNS_NAME}"
log_info "Verify manually:  aws elbv2 describe-listeners --load-balancer-arn ${ALB_ARN}"
log_info "Next: backend/08-cloudfront.sh, the only way in to this ALB."
