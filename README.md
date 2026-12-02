# Cloud Resume

Static resume site on AWS, defined in Terraform and deployed with GitHub Actions.

```text
Browser -> CloudFront (HTTPS) -> private S3 bucket   (Origin Access Control)
Browser -> Lambda function URL -> DynamoDB            (visitor counter, CORS limited to the site)
GitHub Actions -> OIDC -> IAM role -> S3 + CloudFront invalidation
```

## Design choices

- **Private bucket.** Only CloudFront can read it (Origin Access Control). No public access.
- **No stored AWS keys.** GitHub Actions assumes an IAM role through OIDC. The role trusts only
  the `main` branch of this repository and can only upload the page and invalidate the cache.
- **Least-privilege Lambda.** Its role can update one item in one table.
- **CORS limited** to the CloudFront domain instead of `*`.
- **Page is rendered at deploy time.** `index.html` holds `{{CF_URL}}` and `{{COUNTER_URL}}`
  placeholders; the workflow fills them from repository variables.

## Layout

- `index.html` is the site.
- `infra/` holds the Terraform (S3, CloudFront, DynamoDB, Lambda, IAM, OIDC) and `infra/lambda/func.py`.
- `.github/workflows/deploy.yml` deploys the page. `terraform-validate.yml` checks the Terraform.

## Known limits

- Terraform state is local, not in a remote backend.
- The counter URL is public. It cannot read or change anything except add one to the count.
