#!/usr/bin/env bash
# shellcheck source=lib/init.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/init.sh"

# GitHub owner/repo names — shared across environments, only the
# `environment:` claim in each trust policy varies per-environment.
readonly GITHUB_OWNER="Abdulaziz-algharbi"
readonly GITHUB_BACKEND_REPO="order-pools-backend"
readonly GITHUB_FRONTEND_REPO="order-pools-app"

ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
readonly OIDC_HOST="token.actions.githubusercontent.com"
readonly OIDC_PROVIDER_ARN="arn:aws:iam::${ACCOUNT_ID}:oidc-provider/${OIDC_HOST}"

# =====================================================================
# 1. OIDC identity provider — account-wide, created ONCE regardless of
# how many environments exist (it's not environment- or repo-specific;
# it's the trust anchor that says "AWS knows how to verify a token
# signed by GitHub Actions"). Each role below decides WHICH GitHub
# repo/environment is allowed to use that trust anchor, individually.
#
# Why OIDC instead of long-lived AWS access keys stored as GitHub
# secrets: a GitHub Actions job exchanges a short-lived, per-run signed
# token (which GitHub itself issues and AWS verifies against this
# provider) for temporary AWS credentials via sts:AssumeRoleWithWebIdentity.
# There is no static credential to leak, rotate, or accidentally commit —
# the token is worthless outside the exact run that requested it, and
# expires within minutes regardless.
# =====================================================================
log_info "Checking for an existing GitHub Actions OIDC provider..."
PROVIDER_EXISTS="$(aws iam list-open-id-connect-providers \
  --query "length(OpenIDConnectProviderList[?Arn=='${OIDC_PROVIDER_ARN}'])" --output text)"

if [[ "$PROVIDER_EXISTS" == "0" ]]; then
  log_info "Creating OIDC provider for ${OIDC_HOST}..."
  # AWS has independently verified and automatically manages the actual
  # TLS certificate chain for GitHub's OIDC endpoint since 2023 — this
  # thumbprint is still a required field on the API call, but is no
  # longer the security-critical value it was when this feature
  # launched (AWS doesn't rely on it matching a live cert byte-for-byte
  # any more). It's GitHub's long-documented root CA thumbprint, kept
  # here because the API demands *a* value.
  aws iam create-open-id-connect-provider \
    --url "https://${OIDC_HOST}" \
    --client-id-list "sts.amazonaws.com" \
    --thumbprint-list "6938fd4d98bab03faadb97b34396831e3780aea1" \
    --tags "Key=Project,Value=${PROJECT}" "Key=ManagedBy,Value=${TAG_MANAGED_BY}" >/dev/null
else
  log_info "OIDC provider already exists — reusing it."
fi

# create_or_update_role ROLE_NAME TRUST_POLICY_JSON
# Trust policies use the `repository` and `environment` claims directly
# (not the composite `sub` string) — these are separate, well-defined
# top-level claims in every GitHub Actions OIDC token, which sidesteps
# any ambiguity about `sub`'s exact string format (which differs subtly
# for pushes vs. pull requests vs. reusable-workflow calls).
create_or_update_role() {
  local role_name="$1" trust_policy="$2"
  if aws iam get-role --role-name "$role_name" >/dev/null 2>&1; then
    log_info "Role ${role_name} already exists — updating its trust policy..."
    aws iam update-assume-role-policy --role-name "$role_name" --policy-document "$trust_policy"
  else
    log_info "Creating role ${role_name}..."
    aws iam create-role \
      --role-name "$role_name" \
      --assume-role-policy-document "$trust_policy" \
      --tags "Key=Project,Value=${PROJECT}" "Key=Environment,Value=${ENVIRONMENT}" "Key=ManagedBy,Value=${TAG_MANAGED_BY}" \
      >/dev/null
  fi
}

put_policy() {
  local role_name="$1" policy_name="$2" policy_document="$3"
  aws iam put-role-policy --role-name "$role_name" --policy-name "$policy_name" --policy-document "$policy_document"
}

# AWS's IAM API rejects a GitHub OIDC trust policy outright
# (MalformedPolicyDocument) unless its Condition references `sub` or
# `job_workflow_ref` via StringEquals/StringLike — conditioning only on
# other claims like `repository`/`environment` is refused server-side,
# specifically because AWS has seen too many overly-loose GitHub OIDC
# trust policies that only checked `aud`.
#
# The `sub` claim's actual current format (confirmed by decoding a real
# token from a live run, not from documentation — GitHub has changed
# this before and may again) embeds numeric owner/repo IDs:
#   repo:<owner>@<owner_id>/<repo>@<repo_id>:environment:<env>
# e.g. repo:Abdulaziz-algharbi@158807579/order-pools-app@1347144032:environment:dev
# An earlier version of this script used StringEquals with the simpler
# `repo:<owner>/<repo>:environment:<env>` form some older docs describe
# — that value never matched the real claim, so
# sts:AssumeRoleWithWebIdentity was rejected outright even though the
# separate repository/environment checks below were individually
# correct (StringEquals requires every key in the block to match).
# StringLike with the numeric-ID portions wildcarded is what actually
# matches today, while still only matching this exact owner and repo.
trust_policy_for() {
  local repo="$1"
  jq -n --arg oidcArn "$OIDC_PROVIDER_ARN" --arg repo "${GITHUB_OWNER}/${repo}" --arg env "$ENVIRONMENT" \
    --arg subLike "repo:${GITHUB_OWNER}@*/${repo}@*:environment:${ENVIRONMENT}" '{
    Version: "2012-10-17",
    Statement: [{
      Effect: "Allow",
      Principal: { Federated: $oidcArn },
      Action: "sts:AssumeRoleWithWebIdentity",
      Condition: {
        StringEquals: {
          "token.actions.githubusercontent.com:aud": "sts.amazonaws.com",
          "token.actions.githubusercontent.com:repository": $repo,
          "token.actions.githubusercontent.com:environment": $env
        },
        StringLike: {
          "token.actions.githubusercontent.com:sub": $subLike
        }
      }
    }]
  }'
}

# =====================================================================
# 2. No role for deploy.sh/destroy.sh: a person runs those (README,
# "GitHub Actions"). An earlier version of this script created one, with
# full access to nine services, that nothing ever used. Removed here if
# this account still has it.
# =====================================================================
UNUSED_ROLE_NAME="${PROJECT}-${ENVIRONMENT}-infra-deploy"
if aws iam get-role --role-name "$UNUSED_ROLE_NAME" >/dev/null 2>&1; then
  log_info "Deleting the unused role ${UNUSED_ROLE_NAME}..."
  ATTACHED="$(aws iam list-attached-role-policies --role-name "$UNUSED_ROLE_NAME" --query 'AttachedPolicies[].PolicyArn' --output text)"
  for policy_arn in $ATTACHED; do
    aws iam detach-role-policy --role-name "$UNUSED_ROLE_NAME" --policy-arn "$policy_arn"
  done
  INLINE="$(aws iam list-role-policies --role-name "$UNUSED_ROLE_NAME" --query 'PolicyNames[]' --output text)"
  for policy_name in $INLINE; do
    aws iam delete-role-policy --role-name "$UNUSED_ROLE_NAME" --policy-name "$policy_name"
  done
  aws iam delete-role --role-name "$UNUSED_ROLE_NAME"
  aws ssm delete-parameter --name "/${PROJECT}/${ENVIRONMENT}/state/iam/infra-deploy-role-arn" >/dev/null 2>&1 || true
fi

# =====================================================================
# 3. order-pool-<env>-frontend-deploy — tightly scoped: only the one S3
# bucket this environment's frontend uses, CloudFront invalidations, and
# the SSM parameters needed to look those up.
# =====================================================================
FRONTEND_ROLE_NAME="${PROJECT}-${ENVIRONMENT}-frontend-deploy"
create_or_update_role "$FRONTEND_ROLE_NAME" "$(trust_policy_for "$GITHUB_FRONTEND_REPO")"

FRONTEND_POLICY=$(jq -n \
  --arg distributionArn "arn:aws:cloudfront::${ACCOUNT_ID}:distribution/*" \
  --arg bucketArn "arn:aws:s3:::${PROJECT}-${ENVIRONMENT}-frontend" \
  --arg paramArn "arn:aws:ssm:${AWS_REGION}:${ACCOUNT_ID}:parameter/${PROJECT}/${ENVIRONMENT}/state/frontend/*" \
  '{
    Version: "2012-10-17",
    Statement: [
      {
        Sid: "SyncFrontendBucket",
        Effect: "Allow",
        Action: ["s3:PutObject","s3:DeleteObject","s3:ListBucket"],
        Resource: [$bucketArn, "\($bucketArn)/*"]
      },
      {
        Sid: "InvalidateDistributions",
        Effect: "Allow",
        Action: ["cloudfront:CreateInvalidation","cloudfront:GetInvalidation"],
        Resource: $distributionArn
      },
      {
        Sid: "ResolveOwnResourceIds",
        Effect: "Allow",
        Action: ["ssm:GetParameter","ssm:GetParametersByPath"],
        Resource: $paramArn
      }
    ]
  }')
# Any distribution of this account, not just this one: its ID changes when
# an environment is rebuilt, and this script isn't run again then. The
# worst it allows is emptying another environment's cache.
put_policy "$FRONTEND_ROLE_NAME" "${PROJECT}-${ENVIRONMENT}-frontend-scope" "$FRONTEND_POLICY"

FRONTEND_ROLE_ARN="arn:aws:iam::${ACCOUNT_ID}:role/${FRONTEND_ROLE_NAME}"
put_output "$ENVIRONMENT" "iam/frontend-deploy-role-arn" "$FRONTEND_ROLE_ARN"
log_info "Frontend deploy role ready: ${FRONTEND_ROLE_ARN}"

# =====================================================================
# 4. order-pool-<env>-backend-deploy — scoped to the backend's ECR
# repository (pushing the image CI builds),
# SSM commands against instances tagged for this project/environment
# (not a specific instance ID — IDs aren't known at policy-authoring
# time and can change if the instance is ever relaunched), and reading
# the resource IDs under state/backend. Not the app's secrets.
# =====================================================================
BACKEND_ROLE_NAME="${PROJECT}-${ENVIRONMENT}-backend-deploy"
create_or_update_role "$BACKEND_ROLE_NAME" "$(trust_policy_for "$GITHUB_BACKEND_REPO")"

BACKEND_POLICY=$(jq -n \
  --arg stateArn "arn:aws:ssm:${AWS_REGION}:${ACCOUNT_ID}:parameter/${PROJECT}/${ENVIRONMENT}/state/backend/*" \
  --arg documentArn "arn:aws:ssm:${AWS_REGION}::document/AWS-RunShellScript" \
  --arg repositoryArn "arn:aws:ecr:${AWS_REGION}:${ACCOUNT_ID}:repository/${PROJECT}-${ENVIRONMENT}-backend" \
  '{
    Version: "2012-10-17",
    Statement: [
      {
        Sid: "GetRegistryLoginToken",
        Effect: "Allow",
        Action: ["ecr:GetAuthorizationToken"],
        Resource: "*"
      },
      {
        Sid: "PushImages",
        Effect: "Allow",
        Action: [
          "ecr:BatchCheckLayerAvailability","ecr:InitiateLayerUpload","ecr:UploadLayerPart",
          "ecr:CompleteLayerUpload","ecr:PutImage","ecr:BatchGetImage","ecr:DescribeImages"
        ],
        Resource: $repositoryArn
      },
      {
        Sid: "ResolveOwnResourceIds",
        Effect: "Allow",
        Action: ["ssm:GetParameter","ssm:GetParametersByPath"],
        Resource: $stateArn
      },
      {
        Sid: "RecordRelease",
        Effect: "Allow",
        Action: ["ssm:PutParameter"],
        Resource: ($stateArn | sub("\\*$"; "last-release-id"))
      },
      {
        Sid: "SendDeployCommandToTaggedInstances",
        Effect: "Allow",
        Action: ["ssm:SendCommand"],
        Resource: "arn:aws:ec2:*:*:instance/*",
        Condition: {
          StringEquals: { "ssm:resourceTag/Project": "order-pool", "ssm:resourceTag/Environment": "ENV_PLACEHOLDER" }
        }
      },
      {
        Sid: "SendDeployCommandUsingDocument",
        Effect: "Allow",
        Action: ["ssm:SendCommand"],
        Resource: $documentArn
      },
      {
        Sid: "ReadCommandResults",
        Effect: "Allow",
        Action: ["ssm:GetCommandInvocation","ssm:ListCommandInvocations"],
        Resource: "*"
      },
      {
        Sid: "CheckTargetHealth",
        Effect: "Allow",
        # "elbv2" is the AWS CLI service name (aws elbv2
        # describe-target-health) — the actual IAM action namespace for
        # both Classic ELB and ELBv2 is elasticloadbalancing, confirmed
        # live (AccessDenied on elbv2:DescribeTargetHealth — that
        # action name does not exist in IAM at all).
        Action: ["elasticloadbalancing:DescribeTargetHealth"],
        Resource: "*"
      }
    ]
  }' | sed "s/ENV_PLACEHOLDER/${ENVIRONMENT}/")
# Notes on the statements above:
#  - ECR: GetAuthorizationToken has no resource to scope to (see
#    iam/01-ec2-instance-role.sh), so it's "*"; everything that touches
#    an image is limited to this environment's one repository. A push is
#    the four layer-upload actions plus PutImage (the tag). DescribeImages
#    lets CI see that a commit's tag already exists and skip the push —
#    the repository's tags are immutable (backend/05-ecr-repository.sh),
#    so re-pushing it would fail. No delete actions: old images go only
#    through the repository's lifecycle policy.
#  - ssm:SendCommand needed two SEPARATE statements, not one with both
#    resources in its Resource array — confirmed live, the combined
#    form was denied. SendCommand touches both the target instance AND
#    the document in one call, and IAM requires a statement's Condition
#    to hold for every resource it covers. The `ssm:resourceTag/...`
#    condition is meaningful for the EC2 instance (tagged
#    Project=order-pool, Environment=<this env> — see lib/common.sh's
#    tag_spec — rather than a specific instance ARN, which would break
#    the moment an instance is replaced) but AWS-RunShellScript is a
#    shared, AWS-owned document with no tags of that kind at all, so
#    the same condition can never be satisfied for it — which sank the
#    entire statement, including the instance half, when both resources
#    shared one Condition block.
#  - GetCommandInvocation/DescribeTargetHealth don't support resource-
#    level restriction to a single command ID or target group the way
#    S3/SSM-parameter actions do, so Resource is "*" for those two —
#    the SendCommand condition above is what actually bounds which
#    instances this role can ever act on in the first place.
put_policy "$BACKEND_ROLE_NAME" "${PROJECT}-${ENVIRONMENT}-backend-scope" "$BACKEND_POLICY"
# Nothing here touches the app's secrets (/<project>/<env>/backend/*):
# only backend/env-to-ssm.sh writes them, from a laptop, and only the
# instance reads them. This role can still run a script on that instance,
# so whoever controls the backend repo's deploys could reach them there:
# protect that repo's main branch and environment.
# An earlier version of this script did allow it, in a policy of its own.
OLD_SECRETS_POLICY="${PROJECT}-${ENVIRONMENT}-backend-secrets-scope"
if aws iam get-role-policy --role-name "$BACKEND_ROLE_NAME" --policy-name "$OLD_SECRETS_POLICY" >/dev/null 2>&1; then
  log_info "Taking away the backend role's access to the app's secrets..."
  aws iam delete-role-policy --role-name "$BACKEND_ROLE_NAME" --policy-name "$OLD_SECRETS_POLICY"
fi

BACKEND_ROLE_ARN="arn:aws:iam::${ACCOUNT_ID}:role/${BACKEND_ROLE_NAME}"
put_output "$ENVIRONMENT" "iam/backend-deploy-role-arn" "$BACKEND_ROLE_ARN"
log_info "Backend deploy role ready: ${BACKEND_ROLE_ARN}"

echo
log_info "=========================================="
log_info " GitHub Actions OIDC setup complete"
log_info "=========================================="
log_info "Configure these as repository/environment VARIABLES (not secrets — none of these are"
log_info "sensitive, they're role ARNs) in each repo's Settings > Environments > ${ENVIRONMENT}:"
log_info ""
log_info "  ${GITHUB_FRONTEND_REPO}: FRONTEND_DEPLOY_ROLE_ARN = ${FRONTEND_ROLE_ARN}"
log_info "  ${GITHUB_BACKEND_REPO}:  BACKEND_DEPLOY_ROLE_ARN  = ${BACKEND_ROLE_ARN}"
log_info "  Both repos also need: AWS_REGION = ${AWS_REGION}"
log_info ""
log_info "Can be set via: gh variable set NAME --env ${ENVIRONMENT} --body VALUE --repo <owner>/<repo>"
