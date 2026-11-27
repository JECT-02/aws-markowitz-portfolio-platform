# Cognito authentication and the read-only HTTP API for the Reader
# (module `api`). Mirrors the CDK ApiStack. The Reader ships as a container
# image because its requirements include pyarrow (Parquet reads), too heavy
# for a zip package (AGENTS.md section 11.2 archive_file applies only to
# lightweight lambdas).

terraform {
  required_version = ">= 1.10.0, < 2.0.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

locals {
  log_retention_days = 14

  tags = {
    project     = var.project
    env         = var.env
    owner       = "JECT"
    cost-center = "personal-portfolio"
  }
}

variable "project" {
  type        = string
  description = "Project identifier used for resource names and tags."
}

variable "env" {
  type        = string
  description = "Deployment environment (dev or prod)."
}

variable "cognito_domain_prefix" {
  type        = string
  description = "Cognito hosted-UI domain prefix. The prefix is unique within the AWS region, so it is an input with no default (QA-027): a shared name blocks the apply and the fix is to pick another one."

  validation {
    condition     = can(regex("^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$", var.cognito_domain_prefix))
    error_message = "The Cognito domain prefix must be 1-63 characters of lowercase letters, digits and interior hyphens, and must be unique within the region."
  }
}

variable "image_digests" {
  type        = map(string)
  description = "Immutable ECR digest (sha256:<64 hex>) per function, keyed reader and executor. Each digest exists only in its own repository."
  default     = {}

  validation {
    condition = alltrue([
      for digest in values(var.image_digests) : can(regex("^sha256:[0-9a-f]{64}$", digest))
    ])
    error_message = "Every image_digests value must be an immutable sha256 digest (sha256:<64 hex>); mutable tags and 'latest' are forbidden (AGENTS.md 11.2)."
  }
}

variable "code_version" {
  type        = string
  description = "Git SHA recorded in logs."
}

variable "spa_allowed_origin" {
  type        = string
  description = "HTTPS origin of the SPA; empty disables OAuth flows, CORS and restricts nothing else."
  default     = ""
}

variable "looker_connector_callback_urls" {
  type        = list(string)
  description = "HTTPS Apps Script /usercallback URLs of the deployed Looker Studio connector; empty keeps its OAuth flows disabled."
  default     = []
}

variable "bronze_bucket_name" {
  type        = string
  description = "Bronze bucket name (exposed to the Reader for error context)."
}

variable "quarantine_bucket_name" {
  type        = string
  description = "Quarantine bucket name."
}

variable "silver_bucket_name" {
  type        = string
  description = "Silver bucket name."
}

variable "gold_bucket_name" {
  type        = string
  description = "Gold bucket name (read by the Reader)."
}

variable "gold_bucket_arn" {
  type        = string
  description = "Gold bucket ARN."
}

variable "state_table_name" {
  type        = string
  description = "PortfolioState DynamoDB table name."
}

variable "state_table_arn" {
  type        = string
  description = "PortfolioState DynamoDB table ARN."
}

# --- Cognito --------------------------------------------------------------------

resource "aws_cognito_user_pool" "users" {
  name = "${var.project}-users-${var.env}"

  # Sign up is human-administered only: no public self-registration.
  admin_create_user_config {
    allow_admin_create_user_only = true
  }

  auto_verified_attributes = ["email"]
  username_attributes      = ["email"]

  mfa_configuration = "OPTIONAL"
  software_token_mfa_configuration {
    enabled = true
  }

  password_policy {
    minimum_length    = 12
    require_lowercase = true
    require_uppercase = true
    require_numbers   = true
    require_symbols   = true
  }

  account_recovery_setting {
    recovery_mechanism {
      name     = "admin_only"
      priority = 1
    }
  }

  deletion_protection = "ACTIVE"

  tags = local.tags
}

resource "aws_cognito_user_pool_domain" "spa" {
  # The Cognito domain is GLOBAL across all AWS accounts: a generic name
  # collides and fails the apply (N-25). The prefix is configurable with a
  # project-specific default; add a unique suffix in the tfvars if needed.
  domain       = var.cognito_domain_prefix
  user_pool_id = aws_cognito_user_pool.users.id
}

resource "aws_cognito_user_pool_client" "spa" {
  name            = "${var.project}-spa-${var.env}"
  user_pool_id    = aws_cognito_user_pool.users.id
  generate_secret = false
  # ADMIN_USER_PASSWORD_AUTH (demo decision 2026-11-27) lets the operator
  # obtain the rebalance JWT from a script without the hosted UI; the token
  # still carries the real user's cognito:groups and is validated by the
  # API Gateway authorizer and the executor's group check.
  explicit_auth_flows = [
    "ALLOW_USER_SRP_AUTH",
    "ALLOW_REFRESH_TOKEN_AUTH",
    "ALLOW_ADMIN_USER_PASSWORD_AUTH",
  ]

  # PKCE authorization code grant for the SPA, only when the SPA origin is
  # configured (same conditional as the CDK web client).
  allowed_oauth_flows_user_pool_client = var.spa_allowed_origin != ""
  allowed_oauth_flows                  = var.spa_allowed_origin != "" ? ["code"] : null
  allowed_oauth_scopes                 = var.spa_allowed_origin != "" ? ["openid", "email", "profile"] : null
  callback_urls                        = var.spa_allowed_origin != "" ? [var.spa_allowed_origin] : null
  logout_urls                          = var.spa_allowed_origin != "" ? [var.spa_allowed_origin] : null
  supported_identity_providers         = var.spa_allowed_origin != "" ? ["COGNITO"] : null

  prevent_user_existence_errors = "ENABLED"
}

resource "aws_cognito_user_pool_client" "looker_connector" {
  name            = "${var.project}-looker-connector-${var.env}"
  user_pool_id    = aws_cognito_user_pool.users.id
  generate_secret = true
  explicit_auth_flows = [
    "ALLOW_REFRESH_TOKEN_AUTH",
  ]

  # Authorization code grant (confidential client, no PKCE) for the Looker
  # Studio community connector. The callback URL is the Apps Script
  # /usercallback endpoint of the deployed connector script; it is unknown
  # until the connector is deployed, so the variable ships empty and the
  # OAuth configuration is enabled once it is filled in.
  allowed_oauth_flows_user_pool_client = length(var.looker_connector_callback_urls) > 0
  allowed_oauth_flows                  = length(var.looker_connector_callback_urls) > 0 ? ["code"] : null
  allowed_oauth_scopes                 = length(var.looker_connector_callback_urls) > 0 ? ["openid", "email", "profile"] : null
  callback_urls                        = length(var.looker_connector_callback_urls) > 0 ? var.looker_connector_callback_urls : null
  supported_identity_providers         = length(var.looker_connector_callback_urls) > 0 ? ["COGNITO"] : null

  # BI refresh cadence: one re-login per quarter at most.
  refresh_token_validity = 90

  prevent_user_existence_errors = "ENABLED"
}

# --- Reader lambda ----------------------------------------------------------------

# The ECR repositories live in the registry module/root (infra/envs/registry,
# ADR 0004): the images must be published before the Lambdas are created, and
# the repositories must exist before the images are pushed.

variable "repository_urls" {
  type        = map(string)
  description = "ECR repository URL per image; the module reads repository_urls[\"reader\"] and repository_urls[\"executor\"]."
}

data "aws_region" "current" {}
data "aws_caller_identity" "current" {}

resource "aws_iam_role" "reader" {
  name = "${var.project}-${var.env}-reader-lambda"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = "sts:AssumeRole"
        Principal = {
          Service = "lambda.amazonaws.com"
        }
      },
    ]
  })

  tags = local.tags
}

resource "aws_cloudwatch_log_group" "reader" {
  name              = "/aws/lambda/${var.project}-reader-${var.env}"
  retention_in_days = local.log_retention_days

  tags = local.tags
}

resource "aws_iam_role_policy" "reader_logs" {
  name = "logs"
  role = aws_iam_role.reader.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = ["${aws_cloudwatch_log_group.reader.arn}:*"]
      },
      {
        Effect   = "Allow"
        Action   = "logs:CreateLogGroup"
        Resource = ["arn:aws:logs:${data.aws_region.current.name}:${data.aws_caller_identity.current.account_id}:log-group:/aws/lambda/${var.project}-reader-${var.env}"]
      },
    ]
  })
}

resource "aws_iam_role_policy" "reader_permissions" {
  name = "permissions"
  role = aws_iam_role.reader.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "GoldRead"
        Effect   = "Allow"
        Action   = "s3:GetObject"
        Resource = ["${var.gold_bucket_arn}/*"]
      },
      {
        # ListBucket lets S3 answer 404 (not 403) for objects that do not
        # exist yet, so empty states (no backtest run this week) map to a
        # readable "not found" instead of an opaque StorageError.
        Sid      = "GoldList"
        Effect   = "Allow"
        Action   = "s3:ListBucket"
        Resource = [var.gold_bucket_arn]
      },
      {
        Sid      = "StateTableRead"
        Effect   = "Allow"
        Action   = ["dynamodb:GetItem", "dynamodb:Query"]
        Resource = [var.state_table_arn]
      },
      {
        # GET /prices reads the Alpaca keys from SSM at runtime; the
        # GetParameter history is deliberately NOT granted (superseded
        # credentials, mistakes.md QA-025).
        Sid    = "AlpacaCredentialsRead"
        Effect = "Allow"
        Action = "ssm:GetParameter"
        Resource = [
          "arn:aws:ssm:${data.aws_region.current.name}:${data.aws_caller_identity.current.account_id}:parameter${var.alpaca_api_key_parameter}",
          "arn:aws:ssm:${data.aws_region.current.name}:${data.aws_caller_identity.current.account_id}:parameter${var.alpaca_secret_key_parameter}",
        ]
      },
    ]
  })
}

resource "aws_lambda_function" "reader" {
  function_name = "${var.project}-reader-${var.env}"
  role          = aws_iam_role.reader.arn
  description   = "Read-only portfolio API"

  package_type  = "Image"
  architectures = ["x86_64"]
  image_uri     = "${var.repository_urls["reader"]}@${lookup(var.image_digests, "reader", "")}"

  lifecycle {
    precondition {
      condition     = contains(keys(var.repository_urls), "reader")
      error_message = "repository_urls is missing the \"reader\" image; apply infra/envs/registry first."
    }
    precondition {
      condition     = can(regex("^sha256:[0-9a-f]{64}$", lookup(var.image_digests, "reader", "")))
      error_message = "image_digests[\"reader\"] is missing or is not a sha256:<64 hex> digest: pass the Reader image digest in TF_VAR_image_digests."
    }
  }

  image_config {
    command = ["reader.handler.handler"]
  }

  memory_size = 256
  timeout     = 10

  environment {
    variables = {
      CODE_VERSION                = var.code_version
      CONFIG_DIR                  = "/var/task"
      BRONZE_BUCKET               = var.bronze_bucket_name
      QUARANTINE_BUCKET           = var.quarantine_bucket_name
      SILVER_BUCKET               = var.silver_bucket_name
      GOLD_BUCKET                 = var.gold_bucket_name
      STATE_TABLE                 = var.state_table_name
      ALPACA_API_KEY_PARAMETER    = var.alpaca_api_key_parameter
      ALPACA_SECRET_KEY_PARAMETER = var.alpaca_secret_key_parameter
    }
  }

  depends_on = [
    aws_cloudwatch_log_group.reader,
    aws_iam_role_policy.reader_logs,
    aws_iam_role_policy.reader_permissions,
  ]

  tags = local.tags
}

# --- HTTP API ----------------------------------------------------------------------

resource "aws_apigatewayv2_api" "reader" {
  name          = "${var.project}-reader-${var.env}"
  protocol_type = "HTTP"

  dynamic "cors_configuration" {
    for_each = var.spa_allowed_origin != "" ? [1] : []
    content {
      allow_origins = [var.spa_allowed_origin]
      allow_methods = ["GET", "POST"]
      allow_headers = ["Authorization", "Idempotency-Key"]
      max_age       = 3600
    }
  }

  tags = local.tags
}

resource "aws_apigatewayv2_authorizer" "cognito" {
  api_id           = aws_apigatewayv2_api.reader.id
  authorizer_type  = "JWT"
  identity_sources = ["$request.header.Authorization"]
  name             = "cognito"

  jwt_configuration {
    # The SPA and the Looker Studio connector share the same read-only API.
    audience = [aws_cognito_user_pool_client.spa.id, aws_cognito_user_pool_client.looker_connector.id]
    issuer   = "https://cognito-idp.${data.aws_region.current.name}.amazonaws.com/${aws_cognito_user_pool.users.id}"
  }
}

resource "aws_apigatewayv2_integration" "reader" {
  api_id           = aws_apigatewayv2_api.reader.id
  integration_type = "AWS_PROXY"

  integration_uri        = "arn:aws:apigateway:${data.aws_region.current.name}:lambda:path/2015-03-31/functions/${aws_lambda_function.reader.arn}/invocations"
  integration_method     = "POST"
  payload_format_version = "2.0"
}

# Read routes are PUBLIC on purpose (demo decision, 2026-11-24): the SPA
# renders the live portfolio without authentication, and every read route
# only exposes derived portfolio data, never credentials. POST /rebalance
# keeps the JWT authorizer because it submits orders.
resource "aws_apigatewayv2_route" "reader_get" {
  for_each = toset(["/proposal", "/metrics", "/monitor", "/backtest", "/prices"])

  api_id             = aws_apigatewayv2_api.reader.id
  route_key          = "GET ${each.key}"
  target             = "integrations/${aws_apigatewayv2_integration.reader.id}"
  authorization_type = "NONE"
}

resource "aws_apigatewayv2_stage" "default" {
  api_id = aws_apigatewayv2_api.reader.id
  name   = "$default"

  auto_deploy = true

  default_route_settings {
    throttling_burst_limit = 5
    throttling_rate_limit  = 10.0
  }

  tags = local.tags
}

resource "aws_lambda_permission" "api" {
  statement_id  = "AllowExecutionFromHttpApi"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.reader.function_name
  principal     = "apigateway.amazonaws.com"
  source_arn    = "${aws_apigatewayv2_api.reader.execution_arn}/*/*/*"
}

# --- Outputs -------------------------------------------------------------------------

output "api_endpoint" {
  description = "Base URL of the reader HTTP API."
  value       = aws_apigatewayv2_api.reader.api_endpoint
}

output "user_pool_id" {
  description = "Cognito user pool id."
  value       = aws_cognito_user_pool.users.id
}

output "web_client_id" {
  description = "Cognito app client id for the SPA."
  value       = aws_cognito_user_pool_client.spa.id
}

# The provider's `domain` attribute is only the prefix; the hosted UI endpoint
# is "<prefix>.auth.<region>.amazoncognito.com" (AWS Cognito domain format).
output "cognito_hosted_ui_url" {
  description = "HTTPS base URL of the Cognito hosted UI (used by the SPA and the Looker connector)."
  value       = "https://${aws_cognito_user_pool_domain.spa.domain}.auth.${data.aws_region.current.name}.amazoncognito.com"
}

output "looker_connector_client_id" {
  description = "Cognito app client id for the Looker Studio connector."
  value       = aws_cognito_user_pool_client.looker_connector.id
}

output "looker_connector_client_secret" {
  description = "Cognito app client secret for the Looker Studio connector (retrieve with `terraform output`)."
  value       = aws_cognito_user_pool_client.looker_connector.client_secret
  sensitive   = true
}

output "reader_function_name" {
  description = "Reader lambda name."
  value       = aws_lambda_function.reader.function_name
}

output "reader_ecr_repository_uri" {
  description = "Reader ECR repository URI."
  value       = var.repository_urls["reader"]
}
