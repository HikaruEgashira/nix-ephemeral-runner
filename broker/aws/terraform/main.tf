# Broker for a runner host: webhook events -> EventBridge -> SQS, and a Lambda function URL that
# registers JIT runners after validating each request against GitHub.
#
# The host keeps no GitHub token. Its only credential is a TPM-resident key whose certificate
# chains to var.host_ca_pem. IAM Roles Anywhere turns that into one-hour STS credentials that can
# do exactly two things: receive from the queue, and call the broker. A job that escapes to host
# root can use the key while it runs on the host, but cannot copy it, and gets no more than
# "register a runner for a job that is already queued for a host label".

data "aws_region" "current" {}
data "aws_caller_identity" "current" {}

locals {
  # The owners each forwarding account speaks for: those whose lent App lives in that account.
  forward_owners = {
    for account in keys(var.forwarders) : account => [
      for owner, arn in var.lent_apps : owner if split(":", arn)[4] == account
    ]
  }
  # What the rule accepts per owner: the listed repositories, or all of the owner's.
  accepted_repositories = {
    for owner in var.owners : owner => jsondecode(contains(keys(var.repositories), owner)
      ? jsonencode([for name in var.repositories[owner] : "${owner}/${name}"])
    : jsonencode([{ prefix = "${owner}/" }]))
  }
  own_owners = [for owner in var.owners : owner if !contains(keys(var.lent_apps), owner)]
  job_detail = {
    action       = ["queued", "in_progress", "completed"]
    workflow_job = { labels = var.labels }
  }
}

resource "aws_sqs_queue" "queued" {
  name                       = "${var.name}-queued"
  visibility_timeout_seconds = 30
  message_retention_seconds  = 21600
  receive_wait_time_seconds  = 20
  sqs_managed_sse_enabled    = true
}

resource "aws_cloudwatch_event_rule" "queued" {
  name           = "${var.name}-queued"
  event_bus_name = var.event_bus_name
  # in_progress / completed settle the host's queue: a JIT runner may run another queued job of the
  # same label. Because a forwarded event removes a job from the host's queue without asking GitHub,
  # a forwarding account may speak only for its own owners, bound through repository.full_name (the
  # field the host reads), and events from any other account never speak for those owners.
  event_pattern = jsonencode({
    "detail-type" = ["workflow_job"]
    "$or" = concat(
      [for account, owners in local.forward_owners : {
        account = [account]
        detail  = merge(local.job_detail, { repository = { full_name = flatten([for owner in owners : try(local.accepted_repositories[owner], [{ prefix = "${owner}/" }])]) } })
      }],
      [{
        # jsondecode: the two branches have different types.
        account = jsondecode(length(var.forwarders) > 0 ? jsonencode([{ "anything-but" = keys(var.forwarders) }]) : jsonencode([data.aws_caller_identity.current.account_id]))
        # With an allow-list, only this App's served owners pass; without one, every owner that is not lent
        # (the host ignores those it does not serve).
        detail = merge(local.job_detail, jsondecode(length(var.repositories) > 0 && length(local.own_owners) > 0 ? jsonencode({
          repository = { full_name = flatten([for owner in local.own_owners : local.accepted_repositories[owner]]) }
          }) : length(var.lent_apps) > 0 ? jsonencode({
          repository = { full_name = [{ "anything-but" = { prefix = [for owner in keys(var.lent_apps) : "${owner}/"] } }] }
        }) : "{}"))
      }],
    )
  })
}

resource "aws_cloudwatch_event_bus_policy" "forward" {
  count          = length(var.forwarders) > 0 ? 1 : 0
  event_bus_name = var.event_bus_name
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [for account, role in var.forwarders : {
      Sid       = "Forward${account}"
      Effect    = "Allow"
      Principal = { AWS = "arn:aws:iam::${account}:root" }
      Action    = "events:PutEvents"
      Resource  = "arn:aws:events:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:event-bus/${var.event_bus_name}"
      Condition = {
        ArnEquals    = { "aws:PrincipalArn" = role }
        StringEquals = { "events:detail-type" = "workflow_job" }
      }
    }]
  })
}

resource "aws_cloudwatch_event_target" "queued" {
  rule           = aws_cloudwatch_event_rule.queued.name
  event_bus_name = aws_cloudwatch_event_rule.queued.event_bus_name
  arn            = aws_sqs_queue.queued.arn
  retry_policy {
    maximum_retry_attempts       = 4
    maximum_event_age_in_seconds = 600
  }
}

resource "aws_sqs_queue_policy" "queued" {
  queue_url = aws_sqs_queue.queued.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow", Principal = { Service = "events.amazonaws.com" }, Action = "sqs:SendMessage",
      Resource  = aws_sqs_queue.queued.arn,
      Condition = { ArnEquals = { "aws:SourceArn" = aws_cloudwatch_event_rule.queued.arn } }
    }]
  })
}

# ------------------------------------------------------------------ broker

data "archive_file" "broker" {
  type        = "zip"
  source_file = "${path.module}/../lambda/index.mjs"
  output_path = "${path.module}/.terraform/broker.zip"
}

resource "aws_iam_role" "broker" {
  name                 = "${var.name}-broker"
  path                 = var.role_path
  permissions_boundary = var.permissions_boundary
  assume_role_policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Principal = { Service = "lambda.amazonaws.com" }, Action = "sts:AssumeRole" }]
  })
}

resource "aws_cloudwatch_log_group" "broker" {
  name              = "/aws/lambda/${var.name}-broker"
  retention_in_days = var.log_retention_days
}

resource "aws_iam_role_policy" "broker" {
  role = aws_iam_role.broker.name
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat(
      [
        { Effect = "Allow", Action = ["ssm:GetParameters"], Resource = [var.app_id_parameter.arn, var.app_key_parameter.arn] },
        { Effect = "Allow", Action = ["sqs:SendMessage"], Resource = aws_sqs_queue.queued.arn },
        { Effect = "Allow", Action = ["logs:CreateLogStream", "logs:PutLogEvents"], Resource = "${aws_cloudwatch_log_group.broker.arn}:*" },
      ],
      length(var.lent_apps) > 0 ? [{ Effect = "Allow", Action = ["lambda:InvokeFunction"], Resource = values(var.lent_apps) }] : [],
    )
  })
}

resource "aws_lambda_function" "broker" {
  function_name    = "${var.name}-broker"
  role             = aws_iam_role.broker.arn
  runtime          = "nodejs22.x"
  architectures    = ["arm64"]
  handler          = "index.handler"
  filename         = data.archive_file.broker.output_path
  source_code_hash = data.archive_file.broker.output_base64sha256
  memory_size      = 256
  timeout          = 170 # stays under the 3-minute sweep rate
  environment {
    variables = merge({
      OWNERS            = join(",", var.owners)
      LENT_APPS         = jsonencode(var.lent_apps)
      APP_ID_PARAMETER  = var.app_id_parameter.name
      APP_KEY_PARAMETER = var.app_key_parameter.name
      HOST_ROLE_NAME    = aws_iam_role.host.name
      QUEUE_URL         = aws_sqs_queue.queued.url
      LABEL_PREFIX      = var.label_prefix
      LABEL_OS          = var.label_os
      UNIT_PREFIX       = var.unit_prefix
      },
      length(var.sweep_interval_minutes) > 0 ? { SWEEP_INTERVAL_MINUTES = jsonencode(var.sweep_interval_minutes) } : {},
      length(var.repositories) > 0 ? { REPOSITORIES = jsonencode(var.repositories) } : {},
    )
  }
  lifecycle {
    # A misspelled owner would silently keep the default interval, or serve every repository.
    precondition {
      condition     = length(setsubtract(keys(var.sweep_interval_minutes), var.owners)) == 0
      error_message = "Every owner in sweep_interval_minutes must be in owners."
    }
    precondition {
      condition     = length(setsubtract(keys(var.repositories), var.owners)) == 0
      error_message = "Every owner in repositories must be in owners."
    }
  }
  depends_on = [aws_cloudwatch_log_group.broker, aws_iam_role_policy.broker]
}

resource "aws_lambda_function_url" "broker" {
  function_name      = aws_lambda_function.broker.function_name
  authorization_type = "AWS_IAM"
}

# Lost webhooks (and a host restart that dropped its queue) are recovered by re-enqueueing jobs
# still queued after two minutes: every 3 minutes for this App's owners and every 3 hours for lent ones,
# unless var.sweep_interval_minutes sets the owner's interval.
resource "aws_cloudwatch_event_rule" "sweep" {
  name                = "${var.name}-sweep"
  schedule_expression = "rate(3 minutes)"
}

resource "aws_cloudwatch_event_target" "sweep" {
  rule = aws_cloudwatch_event_rule.sweep.name
  arn  = aws_lambda_function.broker.arn
}

resource "aws_lambda_permission" "sweep" {
  function_name = aws_lambda_function.broker.function_name
  action        = "lambda:InvokeFunction"
  principal     = "events.amazonaws.com"
  source_arn    = aws_cloudwatch_event_rule.sweep.arn
}

resource "aws_cloudwatch_metric_alarm" "broker_errors" {
  alarm_name          = "${var.name}-broker-errors"
  namespace           = "AWS/Lambda"
  metric_name         = "Errors"
  dimensions          = { FunctionName = aws_lambda_function.broker.function_name }
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 3
  datapoints_to_alarm = 2
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
}

# ------------------------------------------------------------------ host identity

resource "aws_rolesanywhere_trust_anchor" "host" {
  name    = "${var.name}-host"
  enabled = true
  source {
    source_type = "CERTIFICATE_BUNDLE"
    source_data {
      x509_certificate_data = var.host_ca_pem
    }
  }
}

resource "aws_iam_role" "host" {
  name                 = "${var.name}-host"
  path                 = var.role_path
  max_session_duration = 3600
  permissions_boundary = var.permissions_boundary
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "rolesanywhere.amazonaws.com" }
      Action    = ["sts:AssumeRole", "sts:TagSession", "sts:SetSourceIdentity"]
      Condition = {
        StringEquals = { "aws:PrincipalTag/x509Subject/CN" = var.host_cn }
        ArnEquals    = { "aws:SourceArn" = aws_rolesanywhere_trust_anchor.host.arn }
      }
    }]
  })
}

resource "aws_iam_role_policy" "host" {
  role = aws_iam_role.host.name
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Action = ["sqs:ReceiveMessage", "sqs:DeleteMessage"], Resource = aws_sqs_queue.queued.arn },
      {
        Effect    = "Allow", Action = ["lambda:InvokeFunctionUrl"], Resource = aws_lambda_function.broker.arn,
        Condition = { StringEquals = { "lambda:FunctionUrlAuthType" = "AWS_IAM" } }
      },
      # Function URLs created since 2025-10 also require InvokeFunction, limited here to URL calls.
      {
        Effect    = "Allow", Action = ["lambda:InvokeFunction"], Resource = aws_lambda_function.broker.arn,
        Condition = { Bool = { "lambda:InvokedViaFunctionUrl" = "true" } }
      },
    ]
  })
}

resource "aws_rolesanywhere_profile" "host" {
  name             = "${var.name}-host"
  enabled          = true
  role_arns        = [aws_iam_role.host.arn]
  duration_seconds = 3600
}
