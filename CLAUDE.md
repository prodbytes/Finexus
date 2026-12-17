# Finexus

Data management for finance and operations. The site is served at
**https://finexus.nu01.com**.

## Deployment

Everything is CloudFormation, in the nu01 AWS account, region
us-east-1 (CloudFront certificates must live there). Stacks are tagged
`project=finexus` for cost allocation.

| Template | Stack | Holds |
|---|---|---|
| [infra/site.yaml](infra/site.yaml) | `finexus-web` (`tenancy=GA`) | The ACM certificate (DNS-validated), a private S3 bucket read only by CloudFront (OAC), the primary distribution, the staging distribution, the continuous deployment policy, and the A/AAAA alias records for `finexus.nu01.com` in the `nu01.com` zone |
| [infra/github-deploy.yaml](infra/github-deploy.yaml) | `finexus-github-deploy` (`tenancy=shared`) | The `finexus-github-deploy` role that GitHub Actions assumes (OIDC, no keys) |

### Releases: CloudFront continuous deployment

The bucket holds one folder per release, `releases/<release>/`. The stack
has two parameters that say which folder each distribution serves:
`StagingRelease` and `LiveRelease`. A release is a change to one of them,
never to the template.

1. **Stage.** Every push to `main` runs
   [deploy.yml](.github/workflows/deploy.yml): it builds `dist/site/`
   ([scripts/build.sh](scripts/build.sh)), uploads it as a new release and
   points the staging distribution at it. Staging answers on the real
   domain, only to requests that carry the header `aws-cf-cd-staging: true`:
   `curl -H 'aws-cf-cd-staging: true' https://finexus.nu01.com/`.
2. **Promote.** A manual run of
   [promote.yml](.github/workflows/promote.yml) (`gh workflow run
   promote.yml`) points the primary distribution at the release on staging.
   To roll back, name an older release: `-f release=<release>`.

Both workflows call [scripts/deploy.sh](scripts/deploy.sh), which also runs
by hand with AWS credentials: `stage`, `promote [release]`, `status`. Each
step ends by checking that `/version.json` reports the release. A step
takes a few minutes, because CloudFront redeploys the distribution.

Promotion changes `LiveRelease` through CloudFormation. Don't use
CloudFront's own promote (`update-distribution-with-staging-config`, or
the console's Promote button): it would make the primary differ from the
stack, and it disables the policy.

### Changing the infrastructure

`scripts/deploy.sh infra` deploys [infra/site.yaml](infra/site.yaml) and
`scripts/deploy.sh roles` deploys the role and sets the repository
variable `AWS_DEPLOY_ROLE_ARN`. Both need administrator credentials; the
GitHub role can't change the template's resources.

- The two distributions must stay alike except for their release. To
  change a setting, change `StagingDistribution` first, deploy, test with
  the header, then make the same change to `Distribution`.
- A new stack is created with `ContinuousDeployment=false` and then updated
  to `true`: CloudFront refuses a policy on a distribution being created.
  `infra` does both.
- The staging distribution has no domain name of its own, and the policy
  must stay attached and enabled.
- The role may write `releases/` in the bucket, update the `finexus-web`
  stack, update and invalidate distributions tagged `project=finexus`, and
  read the `nu01.com` zone (CloudFormation checks the `HostedZoneId`
  parameter on every update). A parameter of an AWS-specific type, or a
  resource CI must change, needs a matching permission there.
- The role trusts only this repository's runs on `main` (pushes and manual
  runs), by its immutable id. Don't add `environment:` to the jobs: it
  changes the OIDC subject.

### Cost comes first

The setup is built to cost about nothing while traffic is low. Keep it so,
and when a change adds or changes a cloud resource, say what it will cost.

- No hosted zone of its own ($0.50/month each): the records live in
  `nu01.com`.
- `PriceClass_100`, the cheapest edges. No WAF, no access logs, no
  CloudFront Function, no Route 53 health check, no bucket versioning.
- HTTP/2 only: continuous deployment doesn't work with HTTP/3.
- The edge caches every file until the next release's invalidation
  (`s-maxage` of a year), so the bucket is rarely read. Each release
  invalidates one wildcard path; the first 1,000 paths a month are free.
- Old releases are removed on promote (the live, previous, staging and
  five newest ones stay).
- The staging distribution and the policy have no fixed charge. The
  certificate is free.

## The site

[site/](site/) is a placeholder page. When the project has a real build,
make [scripts/build.sh](scripts/build.sh) produce `dist/site/` with a
`version.json` that has the `release` field.
