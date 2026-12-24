# An example host configuration. The VM test boots it, and nix/tests/config.json (the dispatcher config
# it renders) is the fixture of the Rust tests; `checks.config-fixture` fails when the two drift.
{ lib, ... }:
{
  services.ephemeral-runner = {
    enable = true;
    owners = [
      "acme"
      "prio"
    ];
    cpus = lib.range 0 15;
    memory.budgetGiB = 44;
    gui.enable = true;
    agent.sizes = [
      2
      4
    ];
    priorityRepos = [ "prio/*" ];
    repoCpuShare = 0.5;
    metrics.repos = [ "acme/app" ];
    # The fixture must not change with every commit.
    metrics.revision = null;
    branchCaps = [
      {
        repos = [ "acme/app" ];
        branchPrefix = "bot/";
        max = 2;
      }
    ];
    branchShares = [
      {
        repos = [
          "acme/app"
          "prio/app"
        ];
        branchPrefix = "renovate/";
        cpuShare = 0.5;
      }
    ];
    broker = {
      region = "us-east-1";
      url = "https://broker.example.invalid/";
      queueUrl = "https://sqs.us-east-1.amazonaws.com/000000000000/runners-queued";
      trustAnchorArn = "arn:aws:rolesanywhere:us-east-1:000000000000:trust-anchor/00000000-0000-0000-0000-000000000000";
      profileArn = "arn:aws:rolesanywhere:us-east-1:000000000000:profile/00000000-0000-0000-0000-000000000000";
      roleArn = "arn:aws:iam::000000000000:role/runners-host";
      signingHelper = "aws_signing_helper";
    };
  };
}
