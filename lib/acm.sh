#!/usr/bin/env bash
# TLS certificates, free and renewed by AWS. Only ever `source`d.

# CloudFront only accepts certificates from this region, wherever
# everything else runs. (Everything else uses the environment's own.)
# shellcheck disable=SC2034 # read by the scripts that source this
readonly CLOUDFRONT_CERT_REGION="us-east-1"

# issue_certificate DOMAIN REGION — finds or requests a certificate, proves
# through Route 53 that the domain is ours, and waits until it's issued.
# Sets CERT_ARN. Re-running after a timeout picks up where it left off.
issue_certificate() {
  local domain="$1" region="$2" zone_id record change_id
  # The ID comes as "/hostedzone/Z123".
  zone_id="$(aws route53 list-hosted-zones-by-name --dns-name "${DOMAIN_ROOT}." \
    --query "HostedZones[?Name=='${DOMAIN_ROOT}.'].Id | [0]" --output text)"
  zone_id="${zone_id#/hostedzone/}"
  [[ -n "$zone_id" && "$zone_id" != "None" ]] || die "No Route 53 hosted zone found for ${DOMAIN_ROOT}: aws route53 list-hosted-zones-by-name"
  put_output "$ENVIRONMENT" "dns-tls/hosted-zone-id" "$zone_id"

  CERT_ARN="$(aws acm list-certificates --region "$region" --certificate-statuses ISSUED PENDING_VALIDATION \
    --query "CertificateSummaryList[?DomainName=='${domain}'] | [0].CertificateArn" --output text)"
  if [[ -n "$CERT_ARN" && "$CERT_ARN" != "None" ]]; then
    log_info "Found the certificate for ${domain} in ${region}: ${CERT_ARN} — reusing it."
  else
    log_info "Requesting a certificate for ${domain} in ${region}..."
    CERT_ARN="$(aws acm request-certificate --region "$region" --domain-name "$domain" --validation-method DNS \
      --tags "Key=Project,Value=${PROJECT}" "Key=Environment,Value=${ENVIRONMENT}" "Key=ManagedBy,Value=${TAG_MANAGED_BY}" \
      --query 'CertificateArn' --output text)"
  fi

  # The record that proves it appears a few seconds after the request.
  log_info "Waiting for ACM's validation record..."
  for _ in $(seq 1 20); do
    record="$(aws acm describe-certificate --region "$region" --certificate-arn "$CERT_ARN" \
      --query 'Certificate.DomainValidationOptions[0].ResourceRecord' --output json)"
    [[ "$record" != "null" ]] && break
    sleep 5
  done
  [[ "$record" != "null" ]] || die "ACM gave no validation record within 100 seconds — re-run this script."

  change_id="$(aws route53 change-resource-record-sets --hosted-zone-id "$zone_id" \
    --change-batch "$(jq -n --argjson r "$record" \
      '{Changes:[{Action:"UPSERT",ResourceRecordSet:{Name:$r.Name,Type:$r.Type,TTL:300,ResourceRecords:[{Value:$r.Value}]}}]}')" \
    --query 'ChangeInfo.Id' --output text)"
  aws route53 wait resource-record-sets-changed --id "$change_id"
  log_info "Waiting for ACM to issue the certificate (minutes, sometimes 20)..."
  aws acm wait certificate-validated --region "$region" --certificate-arn "$CERT_ARN"
  log_info "Certificate ready: ${CERT_ARN}"
}
