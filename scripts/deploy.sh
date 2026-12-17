#!/usr/bin/env bash
# Releases Finexus to https://finexus.nu01.com with CloudFront continuous
# deployment: a release is uploaded to its own folder of the site bucket,
# shown first by the staging distribution (to requests that carry the
# header aws-cf-cd-staging: true), and then promoted to the primary one.
#
#   scripts/deploy.sh stage              build, upload and show on staging
#   scripts/deploy.sh promote [release]  make a release live (default: the
#                                        one on staging); an older release
#                                        rolls back
#   scripts/deploy.sh status             what is live and what is on staging
#   scripts/deploy.sh infra              create or update the finexus-web
#                                        stack (infra/site.yaml); admin only
#   scripts/deploy.sh roles              create or update the GitHub deploy
#                                        role and the repository variable;
#                                        admin only
#
# stage and promote are what .github/workflows/ run; they change only the
# stack's LiveRelease and StagingRelease parameters, never its template.
# Settings, from the environment:
#   AWS_REGION  default us-east-1 (CloudFront certificates live there)
#   KEEP        how many of the newest releases promote leaves in the
#               bucket, besides the live, previous and staging ones
#               (default 5)
set -euo pipefail

cd "$(dirname "$0")/.."
export AWS_REGION="${AWS_REGION:-us-east-1}"
export AWS_DEFAULT_REGION="$AWS_REGION"
export AWS_PAGER=""

STACK=finexus-web
ROLES_STACK=finexus-github-deploy
DOMAIN=finexus.nu01.com
ZONE=nu01.com
REPO=prodbytes/Finexus
STAGING_HEADER='aws-cf-cd-staging: true'
KEEP="${KEEP:-5}"

stack_output() { # stack_output <output key> [stack]
  aws cloudformation describe-stacks --stack-name "${2:-$STACK}" \
    --query "Stacks[0].Outputs[?OutputKey=='$1'].OutputValue" --output text
}

stack_parameter() { # stack_parameter <parameter key>
  aws cloudformation describe-stacks --stack-name "$STACK" \
    --query "Stacks[0].Parameters[?ParameterKey=='$1'].ParameterValue" --output text
}

stack_exists() { # stack_exists <stack>
  aws cloudformation describe-stacks --stack-name "$1" >/dev/null 2>&1
}

# Points a distribution at a release: one parameter changes, the template
# and every other parameter stay as deployed.
set_release() { # set_release <LiveRelease|StagingRelease> <release>
  if [[ "$(stack_parameter "$1")" == "$2" ]]; then
    echo "    $1 is already $2"
    return 0
  fi
  local parameters=() key
  for key in $(aws cloudformation describe-stacks --stack-name "$STACK" \
    --query 'Stacks[0].Parameters[].ParameterKey' --output text); do
    if [[ "$key" == "$1" ]]; then
      parameters+=("ParameterKey=$key,ParameterValue=$2")
    else
      parameters+=("ParameterKey=$key,UsePreviousValue=true")
    fi
  done
  echo "    setting $1=$2 (CloudFront takes a few minutes)"
  aws cloudformation update-stack --stack-name "$STACK" --use-previous-template \
    --parameters "${parameters[@]}" >/dev/null
  if ! aws cloudformation wait stack-update-complete --stack-name "$STACK"; then
    echo "error: the update of $STACK failed and was rolled back:" >&2
    aws cloudformation describe-stack-events --stack-name "$STACK" --max-items 20 \
      --query 'StackEvents[?contains(ResourceStatus, `FAILED`) || ResourceStatus==`UPDATE_ROLLBACK_IN_PROGRESS`].[LogicalResourceId,ResourceStatus,ResourceStatusReason]' \
      --output text | head -5 >&2
    return 1
  fi
}

# One wildcard path: the first 1,000 paths a month are free.
invalidate() { # invalidate <distribution id>
  local id
  id="$(aws cloudfront create-invalidation --distribution-id "$1" --paths '/*' \
    --query Invalidation.Id --output text)"
  echo "    waiting for invalidation $id"
  aws cloudfront wait invalidation-completed --distribution-id "$1" --id "$id"
}

# Retried: the edge takes a moment, and at peak hours CloudFront may answer
# a staging request from the primary.
check() { # check <release> [curl options]
  local want="$1" got attempt
  shift
  for attempt in $(seq 1 30); do
    got="$(curl -fsS --max-time 20 "$@" "https://$DOMAIN/version.json" | jq -r .release 2>/dev/null || true)"
    if [[ "$got" == "$want" ]]; then
      return 0
    fi
    echo "    /version.json says '${got:-nothing}', want $want (attempt $attempt/30); retrying in 20 s"
    sleep 20
  done
  return 1
}

release_exists() { # release_exists <bucket> <release>
  aws s3api head-object --bucket "$1" --key "releases/$2/version.json" >/dev/null 2>&1
}

# Removes old releases, keeping the ones in use and the newest $KEEP (their
# names start with the build time, so they sort by age).
prune() { # prune <bucket> <release to keep>...
  local bucket="$1" all release kept newest
  shift
  all="$(aws s3api list-objects-v2 --bucket "$bucket" --prefix releases/ --delimiter / \
    --query 'CommonPrefixes[].Prefix' --output text | tr '\t' '\n' \
    | sed -n 's|^releases/\([A-Za-z0-9._-]\{1,\}\)/$|\1|p' | sort)"
  newest="$(tail -n "$KEEP" <<<"$all")"
  for release in $all; do
    if grep -qxF -- "$release" <<<"$newest"; then
      continue
    fi
    for kept in "$@"; do
      if [[ "$release" == "$kept" ]]; then
        continue 2
      fi
    done
    echo "    removing old release $release"
    aws s3 rm --recursive --only-show-errors "s3://$bucket/releases/$release/"
  done
}

zone_id() {
  local id
  id="$(aws route53 list-hosted-zones-by-name --dns-name "$ZONE" --max-items 1 \
    --query "HostedZones[?Name=='$ZONE.' && Config.PrivateZone==\`false\`].Id | [0]" --output text)"
  id="${id#/hostedzone/}"
  if [[ ! "$id" =~ ^Z[A-Z0-9]+$ ]]; then
    echo "error: no $ZONE hosted zone (got '$id')" >&2
    exit 1
  fi
  echo "$id"
}

case "${1:-}" in
  infra)
    zone="$(zone_id)"
    deploy_site() { # deploy_site <ContinuousDeployment>
      aws cloudformation deploy --stack-name "$STACK" --template-file infra/site.yaml \
        --parameter-overrides "DomainName=$DOMAIN" "HostedZoneId=$zone" "ContinuousDeployment=$1" \
        --tags project=finexus tenancy=GA \
        --no-fail-on-empty-changeset
    }
    if ! stack_exists "$STACK"; then
      echo "==> creating $STACK (certificate, bucket, distributions, records)"
      deploy_site false
    fi
    echo "==> deploying $STACK with the continuous deployment policy attached"
    deploy_site true
    echo "==> $STACK: bucket $(stack_output SiteBucketName), primary $(stack_output DistributionId)," \
      "staging $(stack_output StagingDistributionId)"
    ;;

  roles)
    echo "==> deploying $ROLES_STACK"
    aws cloudformation deploy --stack-name "$ROLES_STACK" \
      --template-file infra/github-deploy.yaml --capabilities CAPABILITY_NAMED_IAM \
      --parameter-overrides \
        "GitHubImmutableRepository=prodbytes@$(gh api "repos/$REPO" --jq .owner.id)/Finexus@$(gh api "repos/$REPO" --jq .id)" \
        "SiteStackName=$STACK" "HostedZoneId=$(zone_id)" \
      --tags project=finexus tenancy=shared \
      --no-fail-on-empty-changeset
    role="$(stack_output DeployRoleArn "$ROLES_STACK")"
    gh variable set AWS_DEPLOY_ROLE_ARN --repo "$REPO" --body "$role"
    echo "==> $REPO's AWS_DEPLOY_ROLE_ARN is $role"
    ;;

  stage)
    bash scripts/build.sh
    release="$(jq -r .release dist/site/version.json)"
    bucket="$(stack_output SiteBucketName)"
    staging="$(stack_output StagingDistributionId)"
    echo "==> uploading $release to s3://$bucket/releases/$release/"
    # The edge keeps everything until the next invalidation (so the bucket
    # is read once per file and edge); browsers revalidate pages on every
    # visit and keep other files for an hour.
    aws s3 sync dist/site/ "s3://$bucket/releases/$release/" --only-show-errors \
      --exclude '*.html' --exclude version.json \
      --cache-control 'public, max-age=3600, s-maxage=31536000'
    aws s3 sync dist/site/ "s3://$bucket/releases/$release/" --only-show-errors \
      --exclude '*' --include '*.html' --include version.json \
      --cache-control 'public, max-age=0, s-maxage=31536000, must-revalidate'
    echo "==> staging $release"
    set_release StagingRelease "$release"
    invalidate "$staging"
    echo "==> checking https://$DOMAIN/ with the header $STAGING_HEADER"
    if ! check "$release" -H "$STAGING_HEADER"; then
      echo "error: staging didn't serve $release" >&2
      exit 1
    fi
    echo "==> $release is on staging: curl -H '$STAGING_HEADER' https://$DOMAIN/"
    echo "    promote it with: scripts/deploy.sh promote $release"
    ;;

  promote)
    bucket="$(stack_output SiteBucketName)"
    distribution="$(stack_output DistributionId)"
    previous="$(stack_parameter LiveRelease)"
    release="${2:-$(stack_parameter StagingRelease)}"
    if [[ ! "$release" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || ! release_exists "$bucket" "$release"; then
      echo "error: no release '$release' in s3://$bucket/releases/ (stage one first)" >&2
      exit 1
    fi
    echo "==> promoting $release (live now: $previous)"
    set_release LiveRelease "$release"
    invalidate "$distribution"
    echo "==> checking https://$DOMAIN/"
    if ! check "$release"; then
      echo "error: https://$DOMAIN/ didn't serve $release" >&2
      exit 1
    fi
    echo "==> https://$DOMAIN/ serves $release"
    if [[ "$previous" != "$release" && "$previous" != none ]]; then
      echo "    roll back with: scripts/deploy.sh promote $previous"
    fi
    prune "$bucket" "$release" "$previous" "$(stack_parameter StagingRelease)"
    ;;

  status)
    echo "live:    $(stack_parameter LiveRelease) (https://$DOMAIN/ serves" \
      "$(curl -fsS --max-time 20 "https://$DOMAIN/version.json" | jq -r .release 2>/dev/null || echo nothing))"
    echo "staging: $(stack_parameter StagingRelease) (with the header, it serves" \
      "$(curl -fsS --max-time 20 -H "$STAGING_HEADER" "https://$DOMAIN/version.json" | jq -r .release 2>/dev/null || echo nothing))"
    ;;

  *)
    sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'
    exit 2
    ;;
esac
