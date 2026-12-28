#!/usr/bin/env bash
# shellcheck source=lib/init.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/init.sh"
# shellcheck source=lib/cloudfront.sh
source "${INFRA_ROOT}/lib/cloudfront.sh"

# --- What this does: the API's front door ------------------------------
#   visitor -> CloudFront -> load balancer -> the instance
# CloudFront absorbs a flood of traffic at its edge, before it reaches the
# one instance (AWS Shield Standard, free). The load balancer only lets
# CloudFront in (security/01-security-groups.sh), so it can't be called
# directly. (AWS has one address list for all of CloudFront, so somebody
# else's distribution isn't kept out by it.)
#
# Nothing is cached: every answer depends on who asks. CachingDisabled
# covers error answers too, and AllViewer passes on every header, cookie
# and query string. That includes Host, which is why the load balancer's
# certificate for BACKEND_DOMAIN is the one CloudFront expects. Both are
# AWS's own policies, with the same ID in every account.
#
# There are now two proxies in front of the app, and it must know: see
# TRUSTED_PROXIES in deploy-remote.sh.tmpl.
ALB_DNS_NAME="$(get_output "$ENVIRONMENT" backend/alb-dns-name)"
CERT_ARN="$(get_output "$ENVIRONMENT" dns-tls/backend-cloudfront-cert-arn)"
for v in ALB_DNS_NAME CERT_ARN; do
  [[ -n "${!v}" && "${!v}" != "None" ]] || die "${v} missing — run dns-tls/01-acm-backend.sh and backend/04-alb.sh first."
done

SETTINGS="$(jq -n --arg comment "OrderPool ${ENVIRONMENT} API" --arg origin "$ALB_DNS_NAME" \
  --arg alias "$BACKEND_DOMAIN" --arg certArn "$CERT_ARN" '{
    Comment: $comment,
    Enabled: true,
    Origins: { Quantity: 1, Items: [{
      Id: "alb",
      DomainName: $origin,
      CustomOriginConfig: {
        HTTPPort: 80, HTTPSPort: 443, OriginProtocolPolicy: "https-only",
        # As long as the load balancer waits (the default is 30 seconds):
        # cancelling a pool asks Thawani for its refunds one by one.
        OriginReadTimeout: 60,
        OriginSslProtocols: { Quantity: 1, Items: ["TLSv1.2"] }
      }
    }]},
    DefaultCacheBehavior: {
      TargetOriginId: "alb",
      ViewerProtocolPolicy: "redirect-to-https",
      AllowedMethods: {
        Quantity: 7, Items: ["GET","HEAD","OPTIONS","PUT","POST","PATCH","DELETE"],
        CachedMethods: { Quantity: 2, Items: ["GET","HEAD"] }
      },
      Compress: false,
      CachePolicyId: "4135ea2d-6df8-44a3-9df3-4b5a84be39ad",
      OriginRequestPolicyId: "216adef6-5c7f-47e4-b989-5492eafa07d3"
    },
    Aliases: { Quantity: 1, Items: [$alias] },
    ViewerCertificate: { ACMCertificateArn: $certArn, SSLSupportMethod: "sni-only", MinimumProtocolVersion: "TLSv1.2_2021" },
    PriceClass: "PriceClass_100"
  }')"
ensure_distribution backend "$BACKEND_DOMAIN" "$SETTINGS"
log_info "Next: dns-tls/02-route53-backend-record.sh."
