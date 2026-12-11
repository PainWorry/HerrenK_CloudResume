# Cloud Resume

My resume as a static site on AWS. Terraform defines all of the infrastructure, and GitHub Actions deploys the page.

**Live:** https://d2x6e73do633c3.cloudfront.net

## Pages

| Tab | Content |
|-----|---------|
| Resume | Experience, skills, projects, visitor counter, emoji reactions |
| Certificates | Cloud certificates |
| Governance Audit Project | Read-only AWS security and cost audit pipeline |
| FleetPulse | GPS telemetry DevOps project: live map, Grafana dashboard, Telegram alerts |
| CloudOps Runner | Windows app that turns PowerShell scripts into AWS ops tools ([repo](https://github.com/PainWorry/CloudOpsRunner)) |

## Architecture

```text
Browser -> CloudFront (HTTPS) -> private S3 bucket          (Origin Access Control)
Browser -> Lambda URL "counter"   -> DynamoDB "views"        (view counter)
Browser -> Lambda URL "reactions" -> DynamoDB "reactions"    (1 reaction per IP)
GitHub Actions -> OIDC -> IAM role -> S3 upload + CloudFront invalidation
Terraform state -> S3 (versioned, encrypted, native lock)
```

## Security choices

- **Private bucket.** Only CloudFront can read it. All public access is blocked.
- **No stored AWS keys.** GitHub Actions assumes an IAM role through OIDC. The role trusts
  only the `main` branch of this repository. It can only upload the page and invalidate the cache.
- **Least-privilege Lambdas.** The counter can update one item in one table. The reactions function
  can get, put, update and delete items in its own table only, with no scan or query.
- **CORS** allows only the CloudFront domain, not `*`.
- **Errors** are logged in CloudWatch. Visitors get a generic message.

## Emoji reactions

- There are six reactions: 👍 ❤️ 😆 😮 😢 😡. Each IP can hold one reaction at a time.
- Click a reaction to add it. Click another one to switch. Click the same one again to remove it.
- The table stores only a salted SHA-256 hash of the IP. It never stores the raw IP.
- One DynamoDB transaction writes the vote and the counts together. Its conditions keep
  one vote per IP, even when one IP sends many clicks at the same time.
- There are no free-text comments, so there is nothing to moderate and no stored XSS.

## Layout

```text
index.html                           the whole site (Tailwind CDN, tabs switched by JS)
assets/fleetpulse/                   FleetPulse screenshots
infra/main.tf                        S3, CloudFront, DynamoDB, Lambda, IAM, OIDC, S3 backend
infra/lambda/func.py                 view counter
infra/lambda/reactions.py            emoji reactions
.github/workflows/deploy.yml         renders and uploads index.html
.github/workflows/terraform-validate.yml   fmt + validate on every push
```

## Deploy

I only run `git push`. Everything after that is automatic ([deploy.yml](.github/workflows/deploy.yml)).

```mermaid
flowchart TD
  A(["1. I edit my resume and git push"]) --> B["2. GitHub sees the change and starts a robot"]
  B --> C["3. Robot logs in to AWS with a temporary pass (OIDC), no saved password"]
  C --> D{"4. Is the page complete?"}
  D -->|"no"| X["Stop: a broken page never goes live"]
  D -->|"yes"| E["5. Copy the page to S3 storage"]
  E --> F["6. Tell CloudFront: forget the old copy"]
  F --> G(["7. Visitors see the new resume"])
```

1. **Push.** I change `index.html` and run `git push`. That is the only manual step.
2. **Start.** GitHub Actions sees the push and starts a temporary runner.
3. **Log in.** GitHub OIDC gets a short-lived AWS role session. No AWS keys are stored in GitHub.
4. **Check.** The runner fills in the real URLs. If one is missing, it stops.
5. **Upload.** The page is copied to the private S3 bucket.
6. **Refresh.** A CloudFront invalidation drops the old cached page.
7. **Live.** Visitors see the new version.

The page is rendered at deploy time. `index.html` holds the placeholders `{{CF_URL}}`,
`{{COUNTER_URL}}` and `{{REACT_URL}}`. The workflow fills them from repository variables.
It fails if any placeholder is left.

Repository variables: `AWS_ROLE_ARN`, `BUCKET`, `DISTRIBUTION_ID`, `CF_URL`, `COUNTER_URL`, `REACT_URL`.

## Run Terraform

The state is in a private S3 bucket. The bucket name contains the account ID, so it is
given at init time and is not stored in this repository.

```powershell
cd infra
terraform init -backend-config="bucket=<state-bucket>"
terraform plan
terraform apply
```

## Known limits

- The Lambda URLs are public. Visitors behind one shared IP (an office or mobile NAT) share one reaction.
- The account's Lambda concurrency quota is 10, so reserved concurrency cannot be set as a cost cap.
- AWS provider v5 cannot set the `InvokedViaFunctionUrl` permission, so a `local-exec` step runs the AWS CLI for it.
