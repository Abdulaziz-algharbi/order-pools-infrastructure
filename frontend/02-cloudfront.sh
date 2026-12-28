#!/usr/bin/env bash
# shellcheck source=lib/init.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/init.sh"
# shellcheck source=lib/cloudfront.sh
source "${INFRA_ROOT}/lib/cloudfront.sh"

BUCKET_NAME="$(get_output "$ENVIRONMENT" frontend/bucket-name)"
CERT_ARN="$(get_output "$ENVIRONMENT" dns-tls/frontend-cert-arn)"
for v in BUCKET_NAME CERT_ARN; do
  [[ -n "${!v}" && "${!v}" != "None" ]] || die "${v} missing — run frontend/01-s3-bucket.sh and dns-tls/03-acm-frontend.sh first."
done

# CloudFront itself is a global service (no --region needed for the CLI
# calls below), but the S3 origin must be addressed by its REGIONAL
# domain name, not the legacy global s3.amazonaws.com one — the global
# endpoint issues a redirect for buckets outside us-east-1 that
# CloudFront's origin fetcher doesn't follow.
BUCKET_REGIONAL_DOMAIN="${BUCKET_NAME}.s3.${AWS_REGION}.amazonaws.com"
OAC_NAME="${PROJECT}-${ENVIRONMENT}-frontend-oac"
ORIGIN_ID="${PROJECT}-${ENVIRONMENT}-s3-origin"

# =====================================================================
# Origin Access Control (OAC) — the modern replacement for the older
# "Origin Access Identity". It lets CloudFront sign its requests to S3
# with SigV4 so the bucket can trust "this request really came from my
# CloudFront distribution" and grant it read access via a bucket policy
# (frontend/03-bucket-policy.sh) — without the bucket ever being public.
# =====================================================================
log_info "Checking for an existing Origin Access Control ${OAC_NAME}..."
OAC_ID="$(aws cloudfront list-origin-access-controls \
  --query "OriginAccessControlList.Items[?Name=='${OAC_NAME}'].Id | [0]" --output text 2>/dev/null || true)"

if [[ -n "$OAC_ID" && "$OAC_ID" != "None" ]]; then
  log_info "Found existing OAC: ${OAC_ID} — reusing it."
else
  log_info "Creating Origin Access Control ${OAC_NAME}..."
  OAC_ID="$(aws cloudfront create-origin-access-control \
    --origin-access-control-config "Name=${OAC_NAME},Description=OrderPool ${ENVIRONMENT} frontend,SigningProtocol=sigv4,SigningBehavior=always,OriginAccessControlOriginType=s3" \
    --query 'OriginAccessControl.Id' --output text)"
fi
put_output "$ENVIRONMENT" "frontend/oac-id" "$OAC_ID"

# =====================================================================
# Security headers, added to every answer: what the browser may do with
# our pages. If the app starts using another site, add it here first, or
# the browser refuses it (it says so in the console).
#   Content-Security-Policy  scripts only from our own files, so injected
#                            ones don't run; images also from Cloudinary;
#                            requests only to our API and to Cloudinary's
#                            upload. Inline styles are allowed: the UI
#                            library positions menus and dialogs with them.
#   frame-ancestors, X-Frame-Options  no other site can show ours in a
#                            frame and trick someone into clicking.
#   Strict-Transport-Security  HTTPS only, remembered for a year.
# =====================================================================
CSP="default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; \
img-src 'self' data: blob: https://res.cloudinary.com; font-src 'self' data:; \
connect-src 'self' https://${BACKEND_DOMAIN} https://api.cloudinary.com; \
object-src 'none'; base-uri 'self'; form-action 'self'; frame-ancestors 'none'"
HEADERS_NAME="${PROJECT}-${ENVIRONMENT}-frontend-headers"
HEADERS="$(jq -n --arg name "$HEADERS_NAME" --arg csp "$CSP" '{
  Name: $name,
  Comment: "OrderPool frontend security headers",
  SecurityHeadersConfig: {
    ContentSecurityPolicy: { Override: true, ContentSecurityPolicy: $csp },
    StrictTransportSecurity: { Override: true, AccessControlMaxAgeSec: 31536000, IncludeSubdomains: false, Preload: false },
    ContentTypeOptions: { Override: true },
    FrameOptions: { Override: true, FrameOption: "DENY" },
    ReferrerPolicy: { Override: true, ReferrerPolicy: "strict-origin-when-cross-origin" }
  }
}')"
HEADERS_ID="$(aws cloudfront list-response-headers-policies --type custom \
  --query "ResponseHeadersPolicyList.Items[?ResponseHeadersPolicy.ResponseHeadersPolicyConfig.Name=='${HEADERS_NAME}'].ResponseHeadersPolicy.Id | [0]" --output text)"
if [[ -n "$HEADERS_ID" && "$HEADERS_ID" != "None" ]]; then
  log_info "Applying the security headers (${HEADERS_ID})..."
  HEADERS_ETAG="$(aws cloudfront get-response-headers-policy --id "$HEADERS_ID" --query 'ETag' --output text)"
  aws cloudfront update-response-headers-policy --id "$HEADERS_ID" --if-match "$HEADERS_ETAG" \
    --response-headers-policy-config "$HEADERS" >/dev/null
else
  log_info "Creating the security headers..."
  HEADERS_ID="$(aws cloudfront create-response-headers-policy --response-headers-policy-config "$HEADERS" \
    --query 'ResponseHeadersPolicy.Id' --output text)"
fi
put_output "$ENVIRONMENT" "frontend/headers-policy-id" "$HEADERS_ID"

# =====================================================================
# The distribution itself
# =====================================================================
# CachingOptimized: AWS's own cache policy for static files, with the same
# ID in every account. Caches by URL only, and compresses.
readonly CACHING_OPTIMIZED_POLICY_ID="658327ea-f89d-4fab-a63d-7e88639e58f6"
SETTINGS="$(jq -n \
  --arg comment "OrderPool ${ENVIRONMENT} frontend" \
  --arg originId "$ORIGIN_ID" \
  --arg originDomain "$BUCKET_REGIONAL_DOMAIN" \
  --arg oacId "$OAC_ID" \
  --arg alias "$FRONTEND_DOMAIN" \
  --arg certArn "$CERT_ARN" \
  --arg cachePolicyId "$CACHING_OPTIMIZED_POLICY_ID" \
  --arg headersId "$HEADERS_ID" \
  '{
    Comment: $comment,
    Enabled: true,
    DefaultRootObject: "index.html",
    Origins: { Quantity: 1, Items: [{
      Id: $originId,
      DomainName: $originDomain,
      OriginAccessControlId: $oacId,
      S3OriginConfig: { OriginAccessIdentity: "" }
    }]},
    DefaultCacheBehavior: {
      TargetOriginId: $originId,
      ViewerProtocolPolicy: "redirect-to-https",
      AllowedMethods: { Quantity: 2, Items: ["GET","HEAD"], CachedMethods: { Quantity: 2, Items: ["GET","HEAD"] } },
      Compress: true,
      CachePolicyId: $cachePolicyId,
      ResponseHeadersPolicyId: $headersId
    },
    # A path like /retailer/pools exists only in the app (React Router), so
    # S3 answers 403 for it. Sending index.html instead lets the app take
    # over after a refresh or from a shared link.
    CustomErrorResponses: { Quantity: 2, Items: [
      { ErrorCode: 403, ResponseCode: "200", ResponsePagePath: "/index.html", ErrorCachingMinTTL: 10 },
      { ErrorCode: 404, ResponseCode: "200", ResponsePagePath: "/index.html", ErrorCachingMinTTL: 10 }
    ]},
    Aliases: { Quantity: 1, Items: [$alias] },
    ViewerCertificate: { ACMCertificateArn: $certArn, SSLSupportMethod: "sni-only", MinimumProtocolVersion: "TLSv1.2_2021" },
    # The cheapest tier: edge locations in North America and Europe.
    PriceClass: "PriceClass_100"
  }')"
ensure_distribution frontend "$FRONTEND_DOMAIN" "$SETTINGS"
log_info "Next: frontend/03-bucket-policy.sh (lets this distribution read the bucket)."
