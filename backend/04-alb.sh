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

  log_info "Waiting for the ALB to become active..."
  aws elbv2 wait load-balancer-available --load-balancer-arns "$ALB_ARN"
fi

ALB_DNS_NAME="$(aws elbv2 describe-load-balancers --load-balancer-arns "$ALB_ARN" --query 'LoadBalancers[0].DNSName' --output text)"

HTTPS_LISTENER_EXISTS="$(aws elbv2 describe-listeners --load-balancer-arn "$ALB_ARN" \
  --query "length(Listeners[?Port==\`443\`])" --output text)"
if [[ "$HTTPS_LISTENER_EXISTS" == "0" ]]; then
  log_info "Creating HTTPS:443 listener (forwards to the target group)..."
  # ELBSecurityPolicy-TLS13-1-2-2021-06 is AWS's current recommended
  # policy: supports TLS 1.3 while still allowing TLS 1.2 for older
  # clients, and excludes older/weaker ciphers by default.
  aws elbv2 create-listener \
    --load-balancer-arn "$ALB_ARN" \
    --protocol HTTPS --port 443 \
    --certificates "CertificateArn=${CERT_ARN}" \
    --ssl-policy ELBSecurityPolicy-TLS13-1-2-2021-06 \
    --default-actions "Type=forward,TargetGroupArn=${TG_ARN}" >/dev/null
else
  log_info "HTTPS:443 listener already exists — skipping."
fi

# No listener on 80: CloudFront sends http:// visitors to https://.

put_output "$ENVIRONMENT" "backend/alb-arn" "$ALB_ARN"
put_output "$ENVIRONMENT" "backend/alb-dns-name" "$ALB_DNS_NAME"

log_info "ALB ready: ${ALB_DNS_NAME}"
log_info "Verify manually:  aws elbv2 describe-listeners --load-balancer-arn ${ALB_ARN}"
log_info "Next: backend/08-cloudfront.sh, the only way in to this ALB."
