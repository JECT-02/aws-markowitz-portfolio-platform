# Daily slow loop (module `pipeline`): ingest -> clean -> optimize -> notify,
# orchestrated by Step Functions and triggered by an EventBridge Scheduler.
#
# Packaging deviation, documented in the branch PR: ingest, clean and
# optimizer all carry pandas/pyarrow requirements, so all three are deployed
# as container images in ECR with a pinned tag (AGENTS.md section 11.2 makes
# archive_file mandatory only for lightweight lambdas; these are not).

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
  schedule_expression = "cron(30 16 ? * MON-FRI *)"
  schedule_timezone   = "America/New_York"
  log_retention_days  = 14

  transient_lambda_errors = [
    "Lambda.ServiceException",
    "Lambda.AWSLambdaException",
    "Lambda.SdkClientException",
    "Lambda.TooManyRequestsException",
  ]

  # Mirrors infra/config.py STRATEGY_ENVIRONMENT: config/strategy.yaml fields
  # -> lambda environment variable names. Values come from `var.strategy`.
  strategy_env_names = {
    risk_aversion           = "RISK_AVERSION"
    transaction_cost_lambda = "TRANSACTION_COST_LAMBDA"
    return_shrinkage_alpha  = "RETURN_SHRINKAGE_ALPHA"
    risk_free_rate_annual   = "RISK_FREE_RATE_ANNUAL"
    max_forward_fill_days   = "MAX_FORWARD_FILL_DAYS"
    window_days             = "WINDOW_DAYS"
    ingest_lookback_days    = "INGEST_LOOKBACK_DAYS"
    rebalance_l1_threshold  = "REBALANCE_L1_THRESHOLD"
    validation_gammas       = "VALIDATION_GAMMAS"
    validation_lambdas      = "VALIDATION_LAMBDAS"
    validation_alphas       = "VALIDATION_ALPHAS"
    validation_windows      = "VALIDATION_WINDOWS"
    validation_folds        = "VALIDATION_FOLDS"
  }

  strategy_environment = {
    for field, env_name in local.strategy_env_names : env_name => var.strategy[field]
    if contains(keys(var.strategy), field)
  }

  lambda_configs = {
    ingest = {
      description = "Daily market data ingestion"
      cmd         = ["ingest.handler.handler"]
      timeout     = 300
      memory      = 1024
    }
    clean = {
      description = "Silver returns cleaning"
      cmd         = ["clean.handler.handler"]
      timeout     = 300
      memory      = 1024
    }
    optimizer = {
      description = "Markowitz optimizer"
      cmd         = ["optimizer.handler.handler"]
      timeout     = 600
      memory      = 2048
    }
    monitor = {
      description = "15-minute live drift monitor"
      cmd         = ["monitor.handler.handler"]
      timeout     = 60
      memory      = 512
    }
  }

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

variable "image_digests" {
  type        = map(string)
  description = "Immutable ECR digest (sha256:<64 hex>) per function, keyed ingest/clean/optimizer/monitor. Each digest exists only in its own repository."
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
  description = "Git SHA recorded in logs and written artifacts."
}

variable "alpaca_api_key_parameter" {
  type        = string
  description = "SSM SecureString path holding the Alpaca API key id."
}

variable "alpaca_secret_key_parameter" {
  type        = string
  description = "SSM SecureString path holding the Alpaca secret key."
}

variable "strategy" {
  type        = map(string)
  description = "Values from config/strategy.yaml rendered as strings."

  validation {
    # Null-tolerant: terraform validate evaluates the rule with no value
    # assigned; an unset required variable still fails at plan/apply with
    # the standard "required variable not set" error. Key sets are compared
    # sorted (keys() does not guarantee order across object literals).
    condition = var.strategy == null || (sort(keys(var.strategy)) == sort(keys(local.strategy_env_names)) && alltrue([
      for value in values(var.strategy) : trimspace(value) != ""
    ]))
    error_message = "strategy must map exactly the 13 strategy.yaml fields (risk_aversion, transaction_cost_lambda, return_shrinkage_alpha, risk_free_rate_annual, max_forward_fill_days, window_days, ingest_lookback_days, rebalance_l1_threshold, validation_gammas, validation_lambdas, validation_alphas, validation_windows, validation_folds) to non-empty strings; empty values usually mean the YAML has keys without values."
  }
}

variable "bronze_bucket_name" {
  type        = string
  description = "Bronze bucket name."
}

variable "bronze_bucket_arn" {
  type        = string
  description = "Bronze bucket ARN."
}

variable "quarantine_bucket_name" {
  type        = string
  description = "Quarantine bucket name."
}

variable "quarantine_bucket_arn" {
  type        = string
  description = "Quarantine bucket ARN."
}

variable "silver_bucket_name" {
  type        = string
  description = "Silver bucket name."
}

variable "silver_bucket_arn" {
  type        = string
  description = "Silver bucket ARN."
}

variable "gold_bucket_name" {
  type        = string
  description = "Gold bucket name."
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

variable "notifications_topic_arn" {
  type        = string
  description = "SNS notifications topic ARN."
}

variable "dlq_arns" {
  type        = map(string)
  description = "Dead-letter queue ARNs keyed by pipeline stage (ingest/clean/optimizer/schedule)."
}

# The ECR repositories live in the registry module/root (infra/envs/registry):
# the images must be published before this module's Lambdas are created, and
# the repositories must exist before the images are pushed (ADR 0004). Each
# function addresses the digest published in its own repository.

variable "repository_urls" {
  type        = map(string)
  description = "ECR repository URL per function image, keyed ingest/clean/optimizer/monitor (from the registry module)."
}

# --- Lambda execution roles (one per function, least privilege) ----------------

locals {
  lambda_assume_policy = jsonencode({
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

  permission_policies = {
    ingest = {
      Statement = [
        {
          Sid    = "BronzeReadWrite"
          Effect = "Allow"
          Action = ["s3:GetObject", "s3:PutObject", "s3:ListBucket"]
          Resource = [
            var.bronze_bucket_arn,
            "${var.bronze_bucket_arn}/*",
          ]
        },
        {
          Sid    = "QuarantineWrite"
          Effect = "Allow"
          Action = ["s3:PutObject", "s3:ListBucket"]
          Resource = [
            var.quarantine_bucket_arn,
            "${var.quarantine_bucket_arn}/*",
          ]
        },
        {
          Sid    = "ReadAlpacaCredentials"
          Effect = "Allow"
          Action = ["ssm:GetParameter"]
          Resource = [
            "arn:${data.aws_partition.current.partition}:ssm:${data.aws_region.current.name}:${data.aws_caller_identity.current.account_id}:parameter${var.alpaca_api_key_parameter}",
            "arn:${data.aws_partition.current.partition}:ssm:${data.aws_region.current.name}:${data.aws_caller_identity.current.account_id}:parameter${var.alpaca_secret_key_parameter}",
          ]
        },
        {
          # Asynchronous invoke failures must land in the stage DLQ; without
          # SendMessage the failed invocation is dropped silently (N-02).
          Sid      = "WriteOwnDeadLetterQueue"
          Effect   = "Allow"
          Action   = ["sqs:SendMessage", "sqs:GetQueueAttributes"]
          Resource = [var.dlq_arns["ingest"]]
        },
      ]
    }
    clean = {
      Statement = [
        {
          Sid    = "BronzeRead"
          Effect = "Allow"
          Action = ["s3:GetObject", "s3:ListBucket"]
          Resource = [
            var.bronze_bucket_arn,
            "${var.bronze_bucket_arn}/*",
          ]
        },
        {
          Sid    = "SilverReadWrite"
          Effect = "Allow"
          Action = ["s3:GetObject", "s3:PutObject", "s3:ListBucket"]
          Resource = [
            var.silver_bucket_arn,
            "${var.silver_bucket_arn}/*",
          ]
        },
        {
          Sid      = "WriteOwnDeadLetterQueue"
          Effect   = "Allow"
          Action   = ["sqs:SendMessage", "sqs:GetQueueAttributes"]
          Resource = [var.dlq_arns["clean"]]
        },
      ]
    }
    optimizer = {
      Statement = [
        {
          Sid    = "BronzeRead"
          Effect = "Allow"
          Action = ["s3:GetObject", "s3:ListBucket"]
          Resource = [
            var.bronze_bucket_arn,
            "${var.bronze_bucket_arn}/*",
          ]
        },
        {
          Sid    = "SilverRead"
          Effect = "Allow"
          Action = ["s3:GetObject", "s3:ListBucket"]
          Resource = [
            var.silver_bucket_arn,
            "${var.silver_bucket_arn}/*",
          ]
        },
        {
          Sid    = "GoldReadWrite"
          Effect = "Allow"
          Action = ["s3:GetObject", "s3:PutObject", "s3:ListBucket"]
          Resource = [
            var.gold_bucket_arn,
            "${var.gold_bucket_arn}/*",
          ]
        },
        {
          Sid    = "StateTableReadWrite"
          Effect = "Allow"
          Action = [
            "dynamodb:GetItem",
            "dynamodb:PutItem",
            "dynamodb:UpdateItem",
            "dynamodb:Query",
            "dynamodb:ConditionCheckItem",
          ]
          Resource = [var.state_table_arn]
        },
        {
          Sid      = "WriteOwnDeadLetterQueue"
          Effect   = "Allow"
          Action   = ["sqs:SendMessage", "sqs:GetQueueAttributes"]
          Resource = [var.dlq_arns["optimizer"]]
        },
      ]
    }
    monitor = {
      Statement = [
        {
          Sid    = "GoldRead"
          Effect = "Allow"
          Action = ["s3:GetObject", "s3:ListBucket"]
          Resource = [
            var.gold_bucket_arn,
            "${var.gold_bucket_arn}/*",
          ]
        },
        {
          # The fast loop only observes: it appends MONITOR records and never
          # reads or rewrites proposal state.
          Sid      = "StateTableMonitorWrite"
          Effect   = "Allow"
          Action   = ["dynamodb:PutItem"]
          Resource = [var.state_table_arn]
        },
        {
          Sid    = "ReadAlpacaCredentials"
          Effect = "Allow"
          Action = ["ssm:GetParameter"]
          Resource = [
            "arn:${data.aws_partition.current.partition}:ssm:${data.aws_region.current.name}:${data.aws_caller_identity.current.account_id}:parameter${var.alpaca_api_key_parameter}",
            "arn:${data.aws_partition.current.partition}:ssm:${data.aws_region.current.name}:${data.aws_caller_identity.current.account_id}:parameter${var.alpaca_secret_key_parameter}",
          ]
        },
        {
          Sid      = "WriteOwnDeadLetterQueue"
          Effect   = "Allow"
          Action   = ["sqs:SendMessage", "sqs:GetQueueAttributes"]
          Resource = [var.dlq_arns["monitor"]]
        },
      ]
    }
  }
}

resource "aws_iam_role" "lambda" {
  for_each = local.lambda_configs

  name               = "${var.project}-${var.env}-${each.key}-lambda"
  assume_role_policy = local.lambda_assume_policy

  tags = local.tags
}

data "aws_iam_policy_document" "lambda_logs" {
  for_each = local.lambda_configs

  statement {
    sid    = "WriteFunctionLogs"
    effect = "Allow"

    actions = [
      "logs:CreateLogStream",
      "logs:PutLogEvents",
    ]
    resources = ["${aws_cloudwatch_log_group.lambda[each.key].arn}:*"]
  }

  statement {
    sid       = "CreateNamedLogGroup"
    effect    = "Allow"
    actions   = ["logs:CreateLogGroup"]
    resources = ["arn:aws:logs:${data.aws_region.current.name}:${data.aws_caller_identity.current.account_id}:log-group:/aws/lambda/${var.project}-${each.key}-${var.env}"]
  }
}

resource "aws_iam_role_policy" "lambda_logs" {
  for_each = local.lambda_configs

  name   = "logs"
  role   = aws_iam_role.lambda[each.key].id
  policy = data.aws_iam_policy_document.lambda_logs[each.key].json
}

resource "aws_iam_role_policy" "lambda_permissions" {
  for_each = local.lambda_configs

  name   = "permissions"
  role   = aws_iam_role.lambda[each.key].id
  policy = jsonencode(local.permission_policies[each.key])
}

data "aws_region" "current" {}
data "aws_caller_identity" "current" {}

# --- Lambda functions (container images) --------------------------------------

resource "aws_cloudwatch_log_group" "lambda" {
  for_each = local.lambda_configs

  name              = "/aws/lambda/${var.project}-${each.key}-${var.env}"
  retention_in_days = local.log_retention_days

  tags = local.tags
}

resource "aws_lambda_function" "pipeline" {
  for_each = local.lambda_configs

  function_name = "${var.project}-${each.key}-${var.env}"
  role          = aws_iam_role.lambda[each.key].arn
  description   = each.value.description

  package_type  = "Image"
  architectures = ["x86_64"]
  image_uri     = "${var.repository_urls[each.key]}@${lookup(var.image_digests, each.key, "")}"

  lifecycle {
    precondition {
      condition     = contains(keys(var.repository_urls), each.key)
      error_message = "repository_urls is missing the \"${each.key}\" image; apply infra/envs/registry first."
    }
    precondition {
      condition     = can(regex("^sha256:[0-9a-f]{64}$", lookup(var.image_digests, each.key, "")))
      error_message = "image_digests[\"${each.key}\"] is missing or is not a sha256:<64 hex> digest: pass one digest per image repository in TF_VAR_image_digests."
    }
  }

  image_config {
    command = each.value.cmd
  }

  memory_size = each.value.memory
  timeout     = each.value.timeout

  environment {
    variables = merge(
      {
        CODE_VERSION = var.code_version
        CONFIG_DIR   = "/var/task/config"
      },
      each.key == "ingest" ? {
        BRONZE_BUCKET               = var.bronze_bucket_name
        QUARANTINE_BUCKET           = var.quarantine_bucket_name
        SILVER_BUCKET               = var.silver_bucket_name
        GOLD_BUCKET                 = var.gold_bucket_name
        ALPACA_API_KEY_PARAMETER    = var.alpaca_api_key_parameter
        ALPACA_SECRET_KEY_PARAMETER = var.alpaca_secret_key_parameter
      } : {},
      each.key == "clean" ? {
        BRONZE_BUCKET     = var.bronze_bucket_name
        QUARANTINE_BUCKET = var.quarantine_bucket_name
        SILVER_BUCKET     = var.silver_bucket_name
        GOLD_BUCKET       = var.gold_bucket_name
      } : {},
      each.key == "optimizer" ? {
        BRONZE_BUCKET     = var.bronze_bucket_name
        QUARANTINE_BUCKET = var.quarantine_bucket_name
        SILVER_BUCKET     = var.silver_bucket_name
        GOLD_BUCKET       = var.gold_bucket_name
        STATE_TABLE       = var.state_table_name
      } : {},
      each.key == "monitor" ? {
        BRONZE_BUCKET               = var.bronze_bucket_name
        QUARANTINE_BUCKET           = var.quarantine_bucket_name
        SILVER_BUCKET               = var.silver_bucket_name
        GOLD_BUCKET                 = var.gold_bucket_name
        STATE_TABLE                 = var.state_table_name
        ALPACA_PAPER                = "true"
        ALPACA_API_KEY_PARAMETER    = var.alpaca_api_key_parameter
        ALPACA_SECRET_KEY_PARAMETER = var.alpaca_secret_key_parameter
      } : {},
      local.strategy_environment,
    )
  }

  dead_letter_config {
    target_arn = var.dlq_arns[each.key]
  }

  depends_on = [
    aws_cloudwatch_log_group.lambda,
    aws_iam_role_policy.lambda_logs,
    aws_iam_role_policy.lambda_permissions,
  ]

  tags = local.tags
}

# Asynchronous invocation: no built-in retries beyond the DLQ hand-off.
resource "aws_lambda_function_event_invoke_config" "pipeline" {
  for_each = aws_lambda_function.pipeline

  function_name = each.value.function_name

  maximum_retry_attempts       = 0
  maximum_event_age_in_seconds = 3600
}
