# Step Functions state machine and the daily EventBridge Scheduler.

locals {
  # N-13: the state machine budget must cover the sum of the stage lambda
  # timeouts plus a scheduling buffer; otherwise a slow ingest or clean
  # starves the optimizer and the run dies in States.Timeout without a
  # clear culprit. (Anomalous-duration alarm is a documented deviation:
  # this project deliberately runs without CloudWatch alarms.)
  stage_timeout_buffer = 60
  stage_timeout_total = (
    aws_lambda_function.pipeline["ingest"].timeout +
    aws_lambda_function.pipeline["clean"].timeout +
    aws_lambda_function.pipeline["optimizer"].timeout +
    local.stage_timeout_buffer
  )

  definition = jsonencode({
    Comment        = "Daily Markowitz pipeline: ingest, clean, optimize, notify"
    TimeoutSeconds = local.stage_timeout_total
    StartAt        = "Ingest"
    States = {
      Ingest = {
        Type     = "Task"
        Resource = "arn:${data.aws_partition.current.partition}:states:::lambda:invoke"
        Parameters = {
          FunctionName = aws_lambda_function.pipeline["ingest"].arn
          Payload = {
            source = "alpaca"
          }
        }
        # The optimized lambda:integration nests the response in Payload;
        # ResultSelector lifts the stage contract to the root state
        # (output.stage_output_contract pins the required keys).
        ResultSelector = {
          "status.$"   = "$.Payload.status"
          "run_id.$"   = "$.Payload.run_id"
          "run_date.$" = "$.Payload.run_date"
          "source.$"   = "$.Payload.source"
          "accepted.$" = "$.Payload.accepted"
        }
        Retry = [
          {
            ErrorEquals     = local.transient_lambda_errors
            IntervalSeconds = 2
            MaxAttempts     = 3
            BackoffRate     = 2.0
          }
        ]
        Catch = [
          {
            ErrorEquals = ["States.ALL"]
            Next        = "NotifyFailure"
            ResultPath  = "$.error"
          }
        ]
        Next = "CheckMarketCalendar"
      }
      CheckMarketCalendar = {
        Type    = "Choice"
        Default = "Clean"
        Choices = [
          {
            Variable     = "$.status"
            StringEquals = "SKIPPED"
            Next         = "MarketClosed"
          }
        ]
      }
      MarketClosed = {
        Type = "Succeed"
      }
      Clean = {
        Type     = "Task"
        Resource = "arn:${data.aws_partition.current.partition}:states:::lambda:invoke"
        Parameters = {
          FunctionName = aws_lambda_function.pipeline["clean"].arn
          Payload = {
            "run_id.$"   = "$.run_id"
            "run_date.$" = "$.run_date"
            "source.$"   = "$.source"
            "accepted.$" = "$.accepted"
          }
        }
        ResultSelector = {
          "status.$"   = "$.Payload.status"
          "run_id.$"   = "$.Payload.run_id"
          "run_date.$" = "$.Payload.run_date"
          "source.$"   = "$.Payload.source"
        }
        Retry = [
          {
            ErrorEquals     = local.transient_lambda_errors
            IntervalSeconds = 2
            MaxAttempts     = 3
            BackoffRate     = 2.0
          }
        ]
        Catch = [
          {
            ErrorEquals = ["States.ALL"]
            Next        = "NotifyFailure"
            ResultPath  = "$.error"
          }
        ]
        Next = "Optimize"
      }
      Optimize = {
        Type     = "Task"
        Resource = "arn:${data.aws_partition.current.partition}:states:::lambda:invoke"
        Parameters = {
          FunctionName = aws_lambda_function.pipeline["optimizer"].arn
          Payload = {
            "run_id.$"   = "$.run_id"
            "run_date.$" = "$.run_date"
            "source.$"   = "$.source"
          }
        }
        ResultSelector = {
          "status.$"             = "$.Payload.status"
          "proposal_id.$"        = "$.Payload.proposal_id"
          "run_id.$"             = "$.Payload.run_id"
          "run_date.$"           = "$.Payload.run_date"
          "weights.$"            = "$.Payload.weights"
          "drift_l1.$"           = "$.Payload.drift_l1"
          "rebalance_required.$" = "$.Payload.rebalance_required"
          "baseline_source.$"    = "$.Payload.baseline_source"
        }
        Retry = [
          {
            ErrorEquals     = local.transient_lambda_errors
            IntervalSeconds = 2
            MaxAttempts     = 3
            BackoffRate     = 2.0
          }
        ]
        Catch = [
          {
            ErrorEquals = ["States.ALL"]
            Next        = "NotifyFailure"
            ResultPath  = "$.error"
          }
        ]
        Next = "NotifySuccess"
      }
      NotifySuccess = {
        Type     = "Task"
        Resource = "arn:${data.aws_partition.current.partition}:states:::sns:publish"
        Parameters = {
          TopicArn = var.notifications_topic_arn
          # SNS accepts a string payload only; the state input is an object.
          "Message.$" = "States.JsonToString($)"
          Subject     = "Portfolio proposal ready"
        }
        Catch = [
          {
            ErrorEquals = ["States.ALL"]
            Next        = "PipelineFailed"
            ResultPath  = "$.error"
          }
        ]
        Next = "PipelineSucceeded"
      }
      PipelineSucceeded = {
        Type = "Succeed"
      }
      NotifyFailure = {
        Type     = "Task"
        Resource = "arn:${data.aws_partition.current.partition}:states:::sns:publish"
        Parameters = {
          TopicArn = var.notifications_topic_arn
          # SNS accepts a string payload only; the state input is an object.
          "Message.$" = "States.JsonToString($)"
          Subject     = "Portfolio pipeline failure"
        }
        Catch = [
          {
            ErrorEquals = ["States.ALL"]
            Next        = "PipelineFailed"
            ResultPath  = "$.error"
          }
        ]
        Next = "PipelineFailed"
      }
      PipelineFailed = {
        Type  = "Fail"
        Error = "PipelineFailure"
        Cause = "A pipeline stage failed"
      }
    }
  })
}

data "aws_partition" "current" {}

# Step Functions execution role.
resource "aws_iam_role" "sfn" {
  name = "${var.project}-${var.env}-pipeline-sfn"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = "sts:AssumeRole"
        Principal = {
          Service = "states.amazonaws.com"
        }
      },
    ]
  })

  tags = local.tags
}

data "aws_iam_policy_document" "sfn" {
  statement {
    sid       = "InvokePipelineLambdas"
    effect    = "Allow"
    actions   = ["lambda:InvokeFunction"]
    resources = [for _, fn in aws_lambda_function.pipeline : fn.arn]
  }

  statement {
    sid       = "PublishNotifications"
    effect    = "Allow"
    actions   = ["sns:Publish"]
    resources = [var.notifications_topic_arn]
  }

  # Step Functions execution logging requires these CloudWatch Logs
  # delivery actions on Resource "*": CreateLogDelivery and friends do not
  # support resource-level permissions (docs.aws.amazon.com/step-functions/
  # latest/dg/cw-logs.html, verified 2026-11-24). Documented exception to
  # the no-wildcard-resources rule of AGENTS.md 11.2.
  statement {
    sid    = "SendExecutionLogs"
    effect = "Allow"
    actions = [
      "logs:CreateLogDelivery",
      "logs:CreateLogStream",
      "logs:GetLogDelivery",
      "logs:UpdateLogDelivery",
      "logs:DeleteLogDelivery",
      "logs:ListLogDeliveries",
      "logs:PutLogEvents",
      "logs:PutResourcePolicy",
      "logs:DescribeResourcePolicies",
      "logs:DescribeLogGroups",
    ]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "sfn" {
  name   = "pipeline"
  role   = aws_iam_role.sfn.id
  policy = data.aws_iam_policy_document.sfn.json
}

resource "aws_cloudwatch_log_group" "sfn" {
  name              = "/aws/states/${var.project}-daily-${var.env}"
  retention_in_days = local.log_retention_days

  tags = local.tags
}

resource "aws_sfn_state_machine" "daily_pipeline" {
  name       = "${var.project}-daily-${var.env}"
  role_arn   = aws_iam_role.sfn.arn
  type       = "STANDARD"
  definition = local.definition

  logging_configuration {
    log_destination        = "${aws_cloudwatch_log_group.sfn.arn}:*"
    include_execution_data = true
    level                  = "ERROR"
  }

  tags = local.tags
}

# --- Daily EventBridge Scheduler ------------------------------------------------

resource "aws_iam_role" "scheduler" {
  name = "${var.project}-${var.env}-pipeline-scheduler"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = "sts:AssumeRole"
        Principal = {
          Service = "scheduler.amazonaws.com"
        }
      },
    ]
  })

  tags = local.tags
}

data "aws_iam_policy_document" "scheduler" {
  statement {
    sid       = "StartPipelineExecution"
    effect    = "Allow"
    actions   = ["states:StartExecution"]
    resources = [aws_sfn_state_machine.daily_pipeline.arn]
  }

  statement {
    sid       = "InvokeMonitorLambda"
    effect    = "Allow"
    actions   = ["lambda:InvokeFunction"]
    resources = [aws_lambda_function.pipeline["monitor"].arn]
  }

  statement {
    sid       = "SendScheduleDeadLetters"
    effect    = "Allow"
    actions   = ["sqs:SendMessage"]
    resources = [var.dlq_arns["schedule"], var.dlq_arns["monitor"]]
  }
}

resource "aws_iam_role_policy" "scheduler" {
  name   = "schedule"
  role   = aws_iam_role.scheduler.id
  policy = data.aws_iam_policy_document.scheduler.json
}

resource "aws_scheduler_schedule" "daily" {
  name        = "${var.project}-daily-${var.env}"
  description = "Daily optimization at the New York close"

  # Reactivation (2026-11-27): the demo runs again with a local monitor
  # capturing every snapshot to monitoring/ for diagnosis.
  state = "ENABLED"

  flexible_time_window {
    mode = "OFF"
  }

  schedule_expression          = local.schedule_expression
  schedule_expression_timezone = local.schedule_timezone

  target {
    arn      = aws_sfn_state_machine.daily_pipeline.arn
    role_arn = aws_iam_role.scheduler.arn
    input    = jsonencode({ source = "alpaca" })

    dead_letter_config {
      arn = var.dlq_arns["schedule"]
    }

    retry_policy {
      maximum_retry_attempts       = 3
      maximum_event_age_in_seconds = 3600
    }
  }
}

# --- Fast-loop EventBridge Scheduler (monitor) ----------------------------------
#
# The cron covers the regular session plus the half-hour margins the
# granularity allows; the handler checks the Alpaca clock and skips runs with
# a closed market, so no writes happen outside trading hours.

resource "aws_scheduler_schedule" "monitor" {
  name        = "${var.project}-monitor-${var.env}"
  description = "Live drift sampling every 15 minutes with an open market"

  # Reactivation (2026-11-27): enabled like the daily schedule.
  state = "ENABLED"

  flexible_time_window {
    mode = "OFF"
  }

  # L-14: the market closes at 16:00 ET, so the 16:00-16:45 window only
  # produced no-op invocations; the fast loop runs 09:30-15:45 ET.
  schedule_expression          = "cron(0/15 9-15 ? * MON-FRI *)"
  schedule_expression_timezone = local.schedule_timezone

  target {
    arn      = aws_lambda_function.pipeline["monitor"].arn
    role_arn = aws_iam_role.scheduler.arn

    dead_letter_config {
      arn = var.dlq_arns["monitor"]
    }

    retry_policy {
      maximum_retry_attempts       = 0
      maximum_event_age_in_seconds = 900
    }
  }
}

# --- Outputs --------------------------------------------------------------------

output "state_machine_arn" {
  description = "Daily pipeline state machine ARN."
  value       = aws_sfn_state_machine.daily_pipeline.arn
}

output "state_machine_name" {
  description = "Daily pipeline state machine name."
  value       = aws_sfn_state_machine.daily_pipeline.name
}

output "function_arns" {
  description = "Pipeline lambda ARNs keyed by stage."
  value       = { for name, fn in aws_lambda_function.pipeline : name => fn.arn }
}

output "function_names" {
  description = "Pipeline lambda names keyed by stage."
  value       = { for name, fn in aws_lambda_function.pipeline : name => fn.function_name }
}

output "ecr_repository_uris" {
  description = "ECR repository URIs keyed by stage."
  value       = var.repository_urls
}

output "stage_output_contract" {
  description = "Keys each stage lambda must return on every code path; the state machine ResultSelector reads exactly these from Payload. Mirrored by the handler tests in tests/unit (see the ResultSelector comment in this file)."
  value = {
    ingest = ["status", "run_id", "run_date", "source", "accepted"]
    clean  = ["status", "run_id", "run_date", "source"]
    optimize = [
      "status",
      "proposal_id",
      "run_id",
      "run_date",
      "weights",
      "drift_l1",
      "rebalance_required",
      "baseline_source",
    ]
  }
}
