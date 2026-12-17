#!/usr/bin/env bash
# Releases Finexus to https://finexus.nu01.com: a release is uploaded to
# its own folder of the site bucket, and the CloudFront distribution is
# then pointed at that folder. The switch is atomic, and the folders of
# earlier releases stay for rolling back.
#
#   scripts/deploy.sh deploy              build, upload and make live
#   scripts/deploy.sh rollback <release>  make an earlier release live again
#   scripts/deploy.sh status              what is live, and the releases kept
#   scripts/deploy.sh infra               create or update the finexus-web
#                                         stack (infra/site.yaml); admin only
#   scripts/deploy.sh roles               create or update the GitHub deploy
#                                         role and the repository variable;
#                                         admin only
#
# deploy and rollback are what .github/workflows/deploy.yml runs; they
# change only the stack's LiveRelease parameter, never its template.
# Settings, from the environment:
#   AWS_REGION  default us-east-1 (CloudFront certificates live there)
#   KEEP        how many of the newest releases stay in the bucket, besides
#               the live and the previous one (default 5)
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
KEEP="${KEEP:-5}"

stack_output() { # stack_output <output key> [stack]
  aws cloudformation describe-stacks --stack-name "${2:-$STACK}" \
    --query "Stacks[0].Outputs[?OutputKey=='$1'].OutputValue" --output text
}

live_release() {
  aws cloudformation describe-stacks --stack-name "$STACK" \
    --query "Stacks[0].Parameters[?ParameterKey=='LiveRelease'].ParameterValue" --output text
}

# Points the distribution at a release: one parameter changes, the template
# and every other parameter stay as deployed.
set_live() { # set_live <release>
  if [[ "$(live_release)" == "$1" ]]; then
    echo "    $1 is already live"
    return 0
  fi
  local parameters=() key
  for key in $(aws cloudformation describe-stacks --stack-name "$STACK" \
    --query 'Stacks[0].Parameters[].ParameterKey' --output text); do
    if [[ "$key" == LiveRelease ]]; then
      parameters+=("ParameterKey=$key,ParameterValue=$1")
    else
      parameters+=("ParameterKey=$key,UsePreviousValue=true")
    fi
  done
  echo "    setting LiveRelease=$1 (CloudFront takes a minute or two)"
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

# Retried: the edge takes a moment.
check() { # check <release>
  local got attempt
  for attempt in $(seq 1 30); do
    got="$(curl -fsS --max-time 20 "https://$DOMAIN/version.json" | jq -r .release 2>/dev/null || true)"
    if [[ "$got" == "$1" ]]; then
      return 0
    fi
    echo "    /version.json says '${got:-nothing}', want $1 (attempt $attempt/30); retrying in 20 s"
    sleep 20
  done
  return 1
}

releases() { # releases <bucket>: their names, oldest first
  aws s3api list-objects-v2 --bucket "$1" --prefix releases/ --delimiter / \
    --query 'CommonPrefixes[].Prefix' --output text | tr '\t' '\n' \
    | sed -n 's|^releases/\([A-Za-z0-9._-]\{1,\}\)/$|\1|p' | sort
}

# Removes old releases, keeping the ones named and the newest $KEEP (their
# names start with the build time, so they sort by age).
prune() { # prune <bucket> <release to keep>...
  local bucket="$1" all release kept newest
  shift
  all="$(releases "$bucket")"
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

# Makes a release that is in the bucket live, and checks the site serves it.
go_live() { # go_live <release>
  local distribution
  distribution="$(stack_output DistributionId)"
  set_live "$1"
  invalidate "$distribution"
  echo "==> checking https://$DOMAIN/"
  if ! check "$1"; then
    echo "error: https://$DOMAIN/ didn't serve $1" >&2
    exit 1
  fi
  echo "==> https://$DOMAIN/ serves $1"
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
    echo "==> deploying $STACK"
    aws cloudformation deploy --stack-name "$STACK" --template-file infra/site.yaml \
      --parameter-overrides "DomainName=$DOMAIN" "HostedZoneId=$(zone_id)" \
      --tags project=finexus tenancy=GA \
      --no-fail-on-empty-changeset
    echo "==> $STACK: bucket $(stack_output SiteBucketName), distribution $(stack_output DistributionId)"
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

  deploy)
    bash scripts/build.sh
    release="$(jq -r .release dist/site/version.json)"
    bucket="$(stack_output SiteBucketName)"
    previous="$(live_release)"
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
    echo "==> releasing $release (live now: $previous)"
    go_live "$release"
    if [[ "$previous" != "$release" && "$previous" != none ]]; then
      echo "    roll back with: scripts/deploy.sh rollback $previous"
    fi
    prune "$bucket" "$release" "$previous"
    ;;

  rollback)
    bucket="$(stack_output SiteBucketName)"
    release="${2:-}"
    if [[ ! "$release" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] \
      || ! aws s3api head-object --bucket "$bucket" --key "releases/$release/version.json" >/dev/null 2>&1; then
      echo "error: no release '$release' in s3://$bucket/releases/. The releases kept:" >&2
      releases "$bucket" >&2
      exit 1
    fi
    echo "==> rolling back to $release (live now: $(live_release))"
    go_live "$release"
    ;;

  status)
    echo "live: $(live_release) (https://$DOMAIN/ serves" \
      "$(curl -fsS --max-time 20 "https://$DOMAIN/version.json" | jq -r .release 2>/dev/null || echo nothing))"
    echo "releases kept:"
    releases "$(stack_output SiteBucketName)" | sed 's/^/  /'
    ;;

  *)
    sed -n '2,21p' "$0" | sed 's/^# \{0,1\}//'
    exit 2
    ;;
esac
