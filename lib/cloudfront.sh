#!/usr/bin/env bash
# CloudFront distributions: created, kept up to date, removed. Only ever
# `source`d. Every change takes 5-15 minutes to reach all edge locations.

# jq: our settings laid over what AWS returned, which also holds the many
# defaults we never mention (an update must send all of them back).
readonly CLOUDFRONT_MERGE='
  def over($have; $want):
    if ($have | type) == "object" and ($want | type) == "object" then
      reduce ($want | keys[]) as $k ($have; .[$k] = over($have[$k]; $want[$k]))
    elif ($have | type) == "array" and ($want | type) == "array" then
      [range($want | length) as $i | over($have[$i]; $want[$i])]
    else $want end;
  # AWS may answer a list such as ["GET","HEAD"] in another order.
  def same_order: walk(if type == "array" and all(.[]; type == "string") then sort else . end);'

# ensure_distribution PART DOMAIN SETTINGS — SETTINGS is a DistributionConfig as
# JSON, without CallerReference. Creates the distribution that serves
# DOMAIN, or updates it if a setting differs. Records its ID and domain
# name under PART (backend or frontend).
ensure_distribution() {
  local part="$1" domain="$2" settings="$3" id current merged name
  id="$(aws cloudfront list-distributions \
    --query "DistributionList.Items[?Aliases.Items && contains(Aliases.Items, '${domain}')].Id | [0]" --output text)"
  if [[ -z "$id" || "$id" == "None" ]]; then
    # Otherwise a changed domain name would leave the old one running, where
    # destroy.sh can't find it any more.
    current="$(get_output "$ENVIRONMENT" "${part}/distribution-id")"
    if distribution_exists "$current"; then
      die "Distribution ${current} serves another domain than ${domain}. To change a domain name, run ./destroy.sh ${ENVIRONMENT} with the old name first."
    fi
    log_info "Creating the distribution for ${domain}..."
    id="$(aws cloudfront create-distribution \
      --distribution-config "$(jq --arg ref "${domain}-$(date -u +%s)" '. + {CallerReference: $ref}' <<<"$settings")" \
      --query 'Distribution.Id' --output text)"
  else
    current="$(aws cloudfront get-distribution-config --id "$id" --output json)"
    merged="$(jq --argjson want "$settings" "${CLOUDFRONT_MERGE} over(.DistributionConfig; \$want)" <<<"$current")"
    if jq -e --argjson merged "$merged" "${CLOUDFRONT_MERGE} (.DistributionConfig | same_order) == (\$merged | same_order)" <<<"$current" >/dev/null; then
      log_info "Distribution ${id} (${domain}) is up to date."
    else
      log_info "Updating distribution ${id} (${domain})..."
      aws cloudfront update-distribution --id "$id" --if-match "$(jq -r '.ETag' <<<"$current")" \
        --distribution-config "$merged" >/dev/null
    fi
  fi
  # Before the long wait: destroy.sh only finds it by this ID, also if
  # someone presses Ctrl-C now.
  put_output "$ENVIRONMENT" "${part}/distribution-id" "$id"
  log_info "Waiting until it's deployed everywhere (often 5-15 minutes after a change)..."
  aws cloudfront wait distribution-deployed --id "$id"
  name="$(aws cloudfront get-distribution --id "$id" --query 'Distribution.DomainName' --output text)"
  put_output "$ENVIRONMENT" "${part}/distribution-domain-name" "$name"
  log_info "Distribution ${id} is ready."
}

# point_at_distribution DOMAIN DIST_DOMAIN_NAME — an alias record, which
# works like a CNAME but is free to look up and allowed anywhere.
point_at_distribution() {
  local domain="$1" target="$2" zone_id change_id
  zone_id="$(get_output "$ENVIRONMENT" dns-tls/hosted-zone-id)"
  [[ -n "$zone_id" && "$zone_id" != "None" ]] || die "zone_id missing — run dns-tls/01-acm-backend.sh first."
  log_info "Pointing ${domain} at ${target}..."
  # Z2FDTNDATAQYW2 is every CloudFront distribution's zone, by AWS's
  # documentation. EvaluateTargetHealth isn't supported for them.
  change_id="$(aws route53 change-resource-record-sets --hosted-zone-id "$zone_id" \
    --change-batch "$(jq -n --arg name "$domain" --arg target "$target" \
      '{Changes:[{Action:"UPSERT",ResourceRecordSet:{Name:$name,Type:"A",
        AliasTarget:{HostedZoneId:"Z2FDTNDATAQYW2",DNSName:$target,EvaluateTargetHealth:false}}}]}')" \
    --query 'ChangeInfo.Id' --output text)"
  aws route53 wait resource-record-sets-changed --id "$change_id"
  log_info "https://${domain} now goes to CloudFront (check: dig +short ${domain})."
}

distribution_exists() { [[ -n "$1" && "$1" != "None" ]] && aws cloudfront get-distribution --id "$1" >/dev/null 2>&1; }

# disable_distribution ID, then delete_distribution ID: AWS only deletes one
# that has been disabled everywhere. Two steps, so that several can be
# disabled at once and waited for together.
disable_distribution() {
  local current
  if ! distribution_exists "$1"; then log_warn "No distribution '${1}' — skipping."; return; fi
  current="$(aws cloudfront get-distribution-config --id "$1" --output json)"
  if [[ "$(jq -r '.DistributionConfig.Enabled' <<<"$current")" == "true" ]]; then
    log_info "Disabling distribution ${1}..."
    aws cloudfront update-distribution --id "$1" --if-match "$(jq -r '.ETag' <<<"$current")" \
      --distribution-config "$(jq '.DistributionConfig | .Enabled = false' <<<"$current")" >/dev/null
  fi
}
delete_distribution() {
  if ! distribution_exists "$1"; then return; fi
  log_info "Waiting until ${1} is disabled everywhere (often 5-15 minutes), then deleting it..."
  aws cloudfront wait distribution-deployed --id "$1"
  aws cloudfront delete-distribution --id "$1" \
    --if-match "$(aws cloudfront get-distribution --id "$1" --query 'ETag' --output text)"
}
