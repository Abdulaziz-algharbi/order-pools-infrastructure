#!/usr/bin/env bash
# shellcheck source=lib/init.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/init.sh"
# shellcheck source=lib/acm.sh
source "${INFRA_ROOT}/lib/acm.sh"

issue_certificate "$FRONTEND_DOMAIN" "$CLOUDFRONT_CERT_REGION"
put_output "$ENVIRONMENT" "dns-tls/frontend-cert-arn" "$CERT_ARN"
