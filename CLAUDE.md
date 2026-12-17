# Finexus

Data management for finance and operations. The site is served at
**https://finexus.nu01.com**.

## Deployment

Everything is CloudFormation, in the nu01 AWS account, region
us-east-1 (CloudFront certificates must live there). Stacks are tagged
`project=finexus` for cost allocation.

| Template | Stack | Holds |
|---|---|---|
| [infra/site.yaml](infra/site.yaml) | `finexus-web` (`tenancy=GA`) | The ACM certificate (DNS-validated), a private S3 bucket read only by CloudFront (OAC), the CloudFront distribution, and the A/AAAA alias records for `finexus.nu01.com` in the `nu01.com` zone |
| [infra/github-deploy.yaml](infra/github-deploy.yaml) | `finexus-github-deploy` (`tenancy=shared`) | The `finexus-github-deploy` role that GitHub Actions assumes (OIDC, no keys) |

### Releases: production only

There is one environment, production. There is no staging: preview a
change on the local dev server before merging it.

Every push to `main` runs [deploy.yml](.github/workflows/deploy.yml): it
builds `dist/site/` ([scripts/build.sh](scripts/build.sh)), uploads it to
its own folder of the bucket, `releases/<release>/`, and points the
distribution at that folder by changing the stack's `LiveRelease`
parameter. The switch is atomic, and it ends by checking that
`/version.json` reports the release. A release changes that parameter,
never the template.

To roll back, make an earlier release live again:
`gh workflow run deploy.yml -f release=<release>`.

The workflow calls [scripts/deploy.sh](scripts/deploy.sh), which also runs
by hand with AWS credentials: `deploy`, `rollback <release>`, and `status`
(what is live, and the releases kept).

### Changing the infrastructure

`scripts/deploy.sh infra` deploys [infra/site.yaml](infra/site.yaml) and
`scripts/deploy.sh roles` deploys the role and sets the repository
variable `AWS_DEPLOY_ROLE_ARN`. Both need administrator credentials; the
GitHub role can't change the template's resources.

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
- The edge caches every file until the next release's invalidation
  (`s-maxage` of a year), so the bucket is rarely read. Each release
  invalidates one wildcard path; the first 1,000 paths a month are free.
- Old releases are removed on deploy (the live, the previous and the five
  newest ones stay).
- The certificate is free.

## The site

[site/](site/) is a placeholder page. When the project has a real build,
make [scripts/build.sh](scripts/build.sh) produce `dist/site/` with a
`version.json` that has the `release` field.

To preview locally: `python3 -m http.server 8000 --bind 127.0.0.1
--directory site`, then open http://localhost:8000/.
