#!/usr/bin/env bash
# The first line of every script here:
#
#   source "$(dirname "${BASH_SOURCE[0]}")/../lib/init.sh"
#
# `source` runs this inside the calling script, with that script's own $1:
# afterwards ENVIRONMENT, INFRA_ROOT, everything in config/common.env and
# config/<env>.env, and the lib/ functions are there, the AWS account has
# been checked, and a command that fails stops the script. A script that
# takes more than an environment sets USAGE first.

# -e stop at the first command that fails; -u an unset variable is an
# error; pipefail a pipeline fails if any part of it does; -E functions
# and $( ) report to the ERR trap too. (Bash still switches -e off inside
# $( ): a function called that way needs its own `|| return 1`.)
set -Eeuo pipefail
trap 'log_error "$(basename "$0") failed at line ${LINENO}${FAILURE_HINT:+ — ${FAILURE_HINT}}"' ERR

INFRA_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=/dev/null
source "${INFRA_ROOT}/lib/common.sh"
# shellcheck source=/dev/null
source "${INFRA_ROOT}/lib/aws-guard.sh"
# shellcheck source=/dev/null
source "${INFRA_ROOT}/lib/state.sh"

ENVIRONMENT="${1:-}"
[[ -n "$ENVIRONMENT" ]] || die "Usage: $0 ${USAGE:-<environment>}   (e.g. $0 dev)"
[[ "$ENVIRONMENT" =~ ^[a-z][a-z0-9-]*$ && -f "${INFRA_ROOT}/config/${ENVIRONMENT}.env" ]] \
  || die "There is no environment '${ENVIRONMENT}': config/${ENVIRONMENT}.env doesn't exist."
# shellcheck source=/dev/null
source "${INFRA_ROOT}/config/common.env"
# shellcheck source=/dev/null
source "${INFRA_ROOT}/config/${ENVIRONMENT}.env"
check_account_region "$ENVIRONMENT"
