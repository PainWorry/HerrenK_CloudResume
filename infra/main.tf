terraform {
  required_version = ">= 1.10" # S3 native state locking

  # State in a versioned, private S3 bucket. The bucket name holds the account ID,
  # so it is passed at init time:
  #   terraform init -backend-config="bucket=herrenk-tfstate-<account-id>"
  backend "s3" {
    key          = "cloud-resume/terraform.tfstate"
    region       = "ap-southeast-1"
    encrypt      = true
    use_lockfile = true
  }
  required_providers {
    aws     = { source = "hashicorp/aws", version = "~> 5.0" }
    random  = { source = "hashicorp/random", version = "~> 3.0" }
    archive = { source = "hashicorp/archive", version = "~> 2.0" }
  }
}

# Credentials come from the environment / shared config. No keys in code.
provider "aws" {
  region = "ap-southeast-1"
}

resource "random_id" "suffix" {
  byte_length = 4
}

# Private bucket: only CloudFront can read it (Origin Access Control).
resource "aws_s3_bucket" "site" {
  bucket = "herrenk-cloud-resume-${random_id.suffix.hex}"
}

resource "aws_s3_bucket_public_access_block" "site" {
  bucket                  = aws_s3_bucket.site.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_cloudfront_origin_access_control" "site" {
  name                              = "cloud-resume-oac-${random_id.suffix.hex}"
  origin_access_control_origin_type = "s3"
  signing_behavior                  = "always"
  signing_protocol                  = "sigv4"
}

resource "aws_cloudfront_distribution" "site" {
  enabled             = true
  comment             = "Cloud resume (static)"
  default_root_object = "index.html"
  price_class         = "PriceClass_100"

  origin {
    domain_name              = aws_s3_bucket.site.bucket_regional_domain_name
    origin_id                = "s3-site"
    origin_access_control_id = aws_cloudfront_origin_access_control.site.id
  }

  default_cache_behavior {
    target_origin_id       = "s3-site"
    viewer_protocol_policy = "redirect-to-https"
    allowed_methods        = ["GET", "HEAD"]
    cached_methods         = ["GET", "HEAD"]
    compress               = true
    # AWS managed policy: CachingOptimized
    cache_policy_id = "658327ea-f89d-4fab-a63d-7e88639e58f6"
  }

  restrictions {
    geo_restriction {
      restriction_type = "none"
    }
  }

  viewer_certificate {
    cloudfront_default_certificate = true
  }
}

data "aws_iam_policy_document" "site" {
  statement {
    sid       = "AllowCloudFrontRead"
    actions   = ["s3:GetObject"]
    resources = ["${aws_s3_bucket.site.arn}/*"]
    principals {
      type        = "Service"
      identifiers = ["cloudfront.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "AWS:SourceArn"
      values   = [aws_cloudfront_distribution.site.arn]
    }
  }
}

resource "aws_s3_bucket_policy" "site" {
  bucket     = aws_s3_bucket.site.id
  policy     = data.aws_iam_policy_document.site.json
  depends_on = [aws_s3_bucket_public_access_block.site]
}

locals {
  site_url    = "https://${aws_cloudfront_distribution.site.domain_name}"
  github_repo = "PainWorry/HerrenK_CloudResume"
}

# ---------- Visitor counter backend ----------

resource "aws_dynamodb_table" "views" {
  name         = "cloud-resume-views-${random_id.suffix.hex}"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "id"

  attribute {
    name = "id"
    type = "S"
  }
}

data "aws_iam_policy_document" "lambda_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "counter" {
  name               = "cloud-resume-counter-${random_id.suffix.hex}"
  assume_role_policy = data.aws_iam_policy_document.lambda_assume.json
}

resource "aws_iam_role_policy_attachment" "counter_logs" {
  role       = aws_iam_role.counter.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
}

# Least privilege: update one item in one table.
data "aws_iam_policy_document" "counter_ddb" {
  statement {
    actions   = ["dynamodb:UpdateItem"]
    resources = [aws_dynamodb_table.views.arn]
  }
}

resource "aws_iam_role_policy" "counter_ddb" {
  name   = "update-view-counter"
  role   = aws_iam_role.counter.id
  policy = data.aws_iam_policy_document.counter_ddb.json
}

data "archive_file" "counter" {
  type        = "zip"
  source_file = "${path.module}/lambda/func.py"
  output_path = "${path.module}/lambda.zip"
}

resource "aws_lambda_function" "counter" {
  function_name    = "cloud-resume-counter-${random_id.suffix.hex}"
  role             = aws_iam_role.counter.arn
  handler          = "func.lambda_handler"
  runtime          = "python3.12"
  filename         = data.archive_file.counter.output_path
  source_code_hash = data.archive_file.counter.output_base64sha256
  timeout          = 5
  memory_size      = 128


  environment {
    variables = {
      TABLE_NAME     = aws_dynamodb_table.views.name
      ALLOWED_ORIGIN = local.site_url
    }
  }
}

resource "aws_lambda_function_url" "counter" {
  function_name      = aws_lambda_function.counter.function_name
  authorization_type = "NONE"

  cors {
    allow_origins = [local.site_url] # only the CloudFront site, not "*"
    allow_methods = ["GET"]
  }
}

# Since late 2025 a public function URL needs a second permission (InvokeFunction,
# limited to calls made through the URL). The AWS provider v5 cannot set that
# condition, so it is added with the AWS CLI. Safe to re-run.
resource "terraform_data" "url_invoke_permission" {
  triggers_replace = [aws_lambda_function.counter.arn]

  provisioner "local-exec" {
    command = "aws lambda add-permission --region ap-southeast-1 --function-name ${aws_lambda_function.counter.function_name} --statement-id FunctionURLInvokeAllowPublicAccess --action lambda:InvokeFunction --principal=* --invoked-via-function-url"
    # Works in bash and Windows cmd. Fails on re-run when the permission exists: checked after apply.
    on_failure = continue
  }
}

# ---------- Reactions backend (one reaction per IP) ----------

resource "aws_dynamodb_table" "reactions" {
  name         = "cloud-resume-reactions-${random_id.suffix.hex}"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "pk" # "counts" or "vote#<salted IP hash>"

  attribute {
    name = "pk"
    type = "S"
  }
}

# Salt for the IP hash, so the table never holds a raw or easily reversed IP.
resource "random_id" "ip_salt" {
  byte_length = 16
}

resource "aws_iam_role" "reactions" {
  name               = "cloud-resume-reactions-${random_id.suffix.hex}"
  assume_role_policy = data.aws_iam_policy_document.lambda_assume.json
}

resource "aws_iam_role_policy_attachment" "reactions_logs" {
  role       = aws_iam_role.reactions.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
}

# Least privilege: item reads and writes in one table. No scan, no query.
# DeleteItem removes a vote when a visitor unclicks.
data "aws_iam_policy_document" "reactions_ddb" {
  statement {
    actions   = ["dynamodb:GetItem", "dynamodb:PutItem", "dynamodb:UpdateItem", "dynamodb:DeleteItem"]
    resources = [aws_dynamodb_table.reactions.arn]
  }
}

resource "aws_iam_role_policy" "reactions_ddb" {
  name   = "reactions-table"
  role   = aws_iam_role.reactions.id
  policy = data.aws_iam_policy_document.reactions_ddb.json
}

data "archive_file" "reactions" {
  type        = "zip"
  source_file = "${path.module}/lambda/reactions.py"
  output_path = "${path.module}/reactions.zip"
}

resource "aws_lambda_function" "reactions" {
  function_name    = "cloud-resume-reactions-${random_id.suffix.hex}"
  role             = aws_iam_role.reactions.arn
  handler          = "reactions.lambda_handler"
  runtime          = "python3.12"
  filename         = data.archive_file.reactions.output_path
  source_code_hash = data.archive_file.reactions.output_base64sha256
  timeout          = 5
  memory_size      = 128

  # No reserved concurrency: this account's quota is 10, and AWS keeps all 10
  # unreserved. Raise the quota, then set reserved_concurrent_executions = 2 as a cost cap.

  environment {
    variables = {
      TABLE_NAME = aws_dynamodb_table.reactions.name
      IP_SALT    = random_id.ip_salt.hex
    }
  }
}

resource "aws_lambda_function_url" "reactions" {
  function_name      = aws_lambda_function.reactions.function_name
  authorization_type = "NONE"

  cors {
    allow_origins = [local.site_url] # only the CloudFront site, not "*"
    allow_methods = ["GET", "POST"]
    allow_headers = ["content-type"]
  }
}

resource "terraform_data" "reactions_url_invoke_permission" {
  triggers_replace = [aws_lambda_function.reactions.arn]

  provisioner "local-exec" {
    command = "aws lambda add-permission --region ap-southeast-1 --function-name ${aws_lambda_function.reactions.function_name} --statement-id FunctionURLInvokeAllowPublicAccess --action lambda:InvokeFunction --principal=* --invoked-via-function-url"
    # Works in bash and Windows cmd. Fails on re-run when the permission exists: checked after apply.
    on_failure = continue
  }
}

# ---------- GitHub Actions deploy role (OIDC, no stored keys) ----------

resource "aws_iam_openid_connect_provider" "github" {
  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
}

data "aws_iam_policy_document" "gha_assume" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }
    # Only the main branch of this one repository can assume the role.
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["repo:${local.github_repo}:ref:refs/heads/main"]
    }
  }
}

resource "aws_iam_role" "gha_deploy" {
  name               = "cloud-resume-gha-deploy-${random_id.suffix.hex}"
  assume_role_policy = data.aws_iam_policy_document.gha_assume.json
}

# Least privilege: upload the page and invalidate the cache. Nothing else.
data "aws_iam_policy_document" "gha_deploy" {
  statement {
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.site.arn}/*"]
  }
  statement {
    actions   = ["cloudfront:CreateInvalidation"]
    resources = [aws_cloudfront_distribution.site.arn]
  }
}

resource "aws_iam_role_policy" "gha_deploy" {
  name   = "deploy-static-site"
  role   = aws_iam_role.gha_deploy.id
  policy = data.aws_iam_policy_document.gha_deploy.json
}

# ---------- Outputs ----------

output "cloudfront_url" {
  value = local.site_url
}

output "bucket" {
  value = aws_s3_bucket.site.id
}

output "distribution_id" {
  value = aws_cloudfront_distribution.site.id
}

output "counter_url" {
  value = aws_lambda_function_url.counter.function_url
}

output "reactions_url" {
  value = aws_lambda_function_url.reactions.function_url
}

output "deploy_role_arn" {
  value = aws_iam_role.gha_deploy.arn
}
