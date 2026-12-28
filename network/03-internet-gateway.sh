#!/usr/bin/env bash
# shellcheck source=lib/init.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/init.sh"

VPC_ID="$(get_output "$ENVIRONMENT" network/vpc-id)"
[[ -n "$VPC_ID" && "$VPC_ID" != "None" ]] || die "No VPC found for '${ENVIRONMENT}' — run 01-vpc.sh first."

# An Internet Gateway (IGW) is the VPC's one and only door to the public
# internet — a horizontally-scaled, AWS-managed resource (no sizing, no
# hourly charge), but it does nothing until (a) attached to a VPC and
# (b) referenced as the target of a 0.0.0.0/0 route (that's
# 04-route-tables.sh — this script only creates and attaches it).
IGW_NAME="${PROJECT}-${ENVIRONMENT}-igw"
log_info "Checking for an existing Internet Gateway ${IGW_NAME}..."
# By name rather than by what's attached to the VPC: one that was created
# but never attached (a run that stopped in between) is found too.
# shellcheck disable=SC2046
IGW_ID="$(aws ec2 describe-internet-gateways \
  --filters $(tag_filters) "Name=tag:Name,Values=${IGW_NAME}" \
  --query 'InternetGateways[0].InternetGatewayId' --output text)"
if [[ -n "$IGW_ID" && "$IGW_ID" != "None" ]]; then
  log_info "Found existing Internet Gateway: ${IGW_ID} — reusing it."
  ATTACHED="$(aws ec2 describe-internet-gateways --internet-gateway-ids "$IGW_ID" \
    --query "length(InternetGateways[0].Attachments[?VpcId=='${VPC_ID}'])" --output text)"
else
  log_info "Creating a new Internet Gateway..."
  IGW_ID="$(aws ec2 create-internet-gateway \
    --tag-specifications "$(tag_spec internet-gateway "$IGW_NAME")" \
    --query 'InternetGateway.InternetGatewayId' --output text)"
  ATTACHED=0 # not looked up: AWS may not know a new one yet for a few seconds
fi
if [[ "$ATTACHED" == "0" ]]; then
  log_info "Attaching ${IGW_ID} to ${VPC_ID}..."
  aws ec2 attach-internet-gateway --internet-gateway-id "$IGW_ID" --vpc-id "$VPC_ID"
fi

put_output "$ENVIRONMENT" "network/igw-id" "$IGW_ID"
log_info "Internet Gateway ready: ${IGW_ID}"
log_info "Verify manually:  aws ec2 describe-internet-gateways --internet-gateway-ids ${IGW_ID}"
log_info "Next: 04-route-tables.sh points a 0.0.0.0/0 route at this IGW."
