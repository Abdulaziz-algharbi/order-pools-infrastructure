#!/usr/bin/env bash
# shellcheck source=lib/init.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/init.sh"
# shellcheck source=lib/cloudfront.sh
source "${INFRA_ROOT}/lib/cloudfront.sh"

TARGET="$(get_output "$ENVIRONMENT" frontend/distribution-domain-name)"
[[ -n "$TARGET" && "$TARGET" != "None" ]] || die "TARGET missing — run frontend/02-cloudfront.sh first."
point_at_distribution "$FRONTEND_DOMAIN" "$TARGET"
