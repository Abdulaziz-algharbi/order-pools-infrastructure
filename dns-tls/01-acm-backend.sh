#!/usr/bin/env bash
# shellcheck source=lib/init.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/init.sh"
# shellcheck source=lib/acm.sh
source "${INFRA_ROOT}/lib/acm.sh"

# The API's domain needs two certificates, because a request to it is
# encrypted twice: from the visitor to CloudFront, and from CloudFront to
# the load balancer, which must have its certificate in its own region.
issue_certificate "$BACKEND_DOMAIN" "$AWS_REGION"
put_output "$ENVIRONMENT" "dns-tls/backend-cert-arn" "$CERT_ARN"

issue_certificate "$BACKEND_DOMAIN" "$CLOUDFRONT_CERT_REGION"
put_output "$ENVIRONMENT" "dns-tls/backend-cloudfront-cert-arn" "$CERT_ARN"
