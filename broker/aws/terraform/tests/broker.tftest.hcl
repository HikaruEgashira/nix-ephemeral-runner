# tofu test: plans the module against mock providers; no AWS call is made.
mock_provider "aws" {
  mock_data "aws_caller_identity" {
    defaults = { account_id = "111111111111" }
  }
  mock_data "aws_region" {
    defaults = { region = "us-east-1" }
  }
  # The provider checks the ARNs that other resources refer to.
  mock_resource "aws_sqs_queue" {
    defaults = { arn = "arn:aws:sqs:us-east-1:111111111111:mock" }
  }
  mock_resource "aws_cloudwatch_event_rule" {
    defaults = { arn = "arn:aws:events:us-east-1:111111111111:rule/mock" }
  }
  mock_resource "aws_iam_role" {
    defaults = { arn = "arn:aws:iam::111111111111:role/mock" }
  }
  mock_resource "aws_lambda_function" {
    defaults = { arn = "arn:aws:lambda:us-east-1:111111111111:function:mock" }
  }
}
mock_provider "archive" {}

variables {
  event_bus_name    = "github-webhooks"
  owners            = ["own-org", "lent-org"]
  labels            = ["self-2vcpu-ubuntu-2404"]
  app_id_parameter  = { name = "/app/id", arn = "arn:aws:ssm:us-east-1:111111111111:parameter/app/id" }
  app_key_parameter = { name = "/app/key", arn = "arn:aws:ssm:us-east-1:111111111111:parameter/app/key" }
  host_ca_pem       = "pem"
  host_cn           = "runner-host-1"
  lent_apps         = { "lent-org" = "arn:aws:lambda:us-east-1:222222222222:function:lend" }
  forwarders        = { "222222222222" = "arn:aws:iam::222222222222:role/forward" }
}

run "defaults_change_nothing" {
  command = plan
  assert {
    condition     = aws_iam_role.broker.path == "/" && aws_iam_role.host.path == "/"
    error_message = "The default role path is not IAM's own default."
  }
  assert {
    condition = toset(keys(aws_lambda_function.broker.environment[0].variables)) == toset([
      "OWNERS", "LENT_APPS", "APP_ID_PARAMETER", "APP_KEY_PARAMETER", "HOST_ROLE_NAME", "QUEUE_URL",
      "LABEL_PREFIX", "LABEL_OS", "UNIT_PREFIX",
    ])
    error_message = "The function's environment gained or lost a variable."
  }
  # The pattern v0.2.1 renders for these inputs.
  assert {
    condition = aws_cloudwatch_event_rule.queued.event_pattern == jsonencode({
      "$or" = [
        {
          account = ["222222222222"]
          detail = {
            action       = ["queued", "in_progress", "completed"]
            repository   = { full_name = [{ prefix = "lent-org/" }] }
            workflow_job = { labels = ["self-2vcpu-ubuntu-2404"] }
          }
        },
        {
          account = [{ "anything-but" = ["222222222222"] }]
          detail = {
            action       = ["queued", "in_progress", "completed"]
            repository   = { full_name = [{ "anything-but" = { prefix = ["lent-org/"] } }] }
            workflow_job = { labels = ["self-2vcpu-ubuntu-2404"] }
          }
        },
      ]
      "detail-type" = ["workflow_job"]
    })
    error_message = "The queue rule's pattern changed."
  }
}

run "defaults_without_lent_apps" {
  command = plan
  variables {
    owners     = ["own-org"]
    lent_apps  = {}
    forwarders = {}
  }
  assert {
    condition = aws_cloudwatch_event_rule.queued.event_pattern == jsonencode({
      "$or" = [{
        account = ["111111111111"]
        detail = {
          action       = ["queued", "in_progress", "completed"]
          workflow_job = { labels = ["self-2vcpu-ubuntu-2404"] }
        }
      }]
      "detail-type" = ["workflow_job"]
    })
    error_message = "The queue rule's pattern changed."
  }
}

run "shared_account" {
  command = plan
  variables {
    owners                 = ["own-org", "own-user", "lent-org"]
    role_path              = "/runners/"
    sweep_interval_minutes = { "own-org" = 180, "lent-org" = 3 }
    repositories           = { "own-org" = ["app", "infra"] }
  }
  assert {
    condition     = aws_iam_role.broker.path == "/runners/" && aws_iam_role.host.path == "/runners/"
    error_message = "A role is outside role_path."
  }
  assert {
    condition     = jsondecode(aws_lambda_function.broker.environment[0].variables.SWEEP_INTERVAL_MINUTES) == { "own-org" = 180, "lent-org" = 3 }
    error_message = "The function does not get the intervals."
  }
  assert {
    condition     = jsonencode(jsondecode(aws_lambda_function.broker.environment[0].variables.REPOSITORIES)) == jsonencode({ "own-org" = ["app", "infra"] })
    error_message = "The function does not get the allow-list."
  }
  assert {
    condition = [for branch in jsondecode(aws_cloudwatch_event_rule.queued.event_pattern)["$or"] : jsonencode(branch.detail.repository.full_name)] == [
      jsonencode([{ prefix = "lent-org/" }]),
      jsonencode(["own-org/app", "own-org/infra", { prefix = "own-user/" }]),
    ]
    error_message = "The queue rule accepts other repositories."
  }
}

run "lent_owner_with_an_allow_list" {
  command = plan
  variables {
    repositories = { "lent-org" = ["ci"] }
  }
  assert {
    condition = [for branch in jsondecode(aws_cloudwatch_event_rule.queued.event_pattern)["$or"] : jsonencode(branch.detail.repository.full_name)] == [
      jsonencode(["lent-org/ci"]),
      jsonencode([{ prefix = "own-org/" }]),
    ]
    error_message = "The queue rule accepts other repositories."
  }
}

run "unknown_owners_are_refused" {
  command = plan
  variables {
    sweep_interval_minutes = { "own-orq" = 180 }
    repositories           = { "own-orq" = ["app"] }
  }
  expect_failures = [aws_lambda_function.broker]
}

run "malformed_values_are_refused" {
  command = plan
  variables {
    role_path              = "runners"
    sweep_interval_minutes = { "own-org" = 10 }
    repositories           = { "own-org" = ["own-org/app"] }
  }
  expect_failures = [var.role_path, var.sweep_interval_minutes, var.repositories]
}
