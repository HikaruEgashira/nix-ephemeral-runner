# Values for services.ephemeral-runner.broker (none of them is a secret).
output "broker" {
  value = {
    region           = data.aws_region.current.region
    url              = aws_lambda_function_url.broker.function_url
    queue_url        = aws_sqs_queue.queued.url
    trust_anchor_arn = aws_rolesanywhere_trust_anchor.host.arn
    profile_arn      = aws_rolesanywhere_profile.host.arn
    role_arn         = aws_iam_role.host.arn
  }
}
