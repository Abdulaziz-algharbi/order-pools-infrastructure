#!/usr/bin/env bash
# shellcheck source=lib/init.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/init.sh"
# shellcheck source=lib/cloudfront.sh
source "${INFRA_ROOT}/lib/cloudfront.sh"

TARGET="$(get_output "$ENVIRONMENT" backend/distribution-domain-name)"
[[ -n "$TARGET" && "$TARGET" != "None" ]] || die "TARGET missing — run backend/08-cloudfront.sh first."
point_at_distribution "$BACKEND_DOMAIN" "$TARGET"
