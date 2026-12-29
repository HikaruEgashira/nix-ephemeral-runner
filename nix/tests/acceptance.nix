# Runs the acceptance test in slots started like jobs. The test needs the internet, so it is not a
# flake check: CI builds the driver and runs it outside the sandbox
#   $(nix build --print-out-paths .#legacyPackages.x86_64-linux.acceptance.driver)/bin/nixos-test-driver
{ self }:
{ lib, pkgs, ... }:
{
  name = "ephemeral-runner-acceptance";

  globalTimeout = 2400;

  nodes.host = {
    imports = [
      self.nixosModules.default
      ./example.nix
    ];
    virtualisation = {
      memorySize = 10240;
      cores = 4;
      diskSize = 40960;
      writableStoreUseTmpfs = false;
    };
    services.ephemeral-runner = {
      cpus = lib.mkForce (lib.range 0 3);
      sizes = lib.mkForce [ 2 4 ];
      memory.budgetGiB = lib.mkForce 8;
      memory.floorGiB = lib.mkForce 1;
      job.extraPackages = [ pkgs.hello ];
    };
    # Slots need ID-mapped mounts of overlayfs, which the default 6.18 kernel refuses.
    boot.kernelPackages = pkgs.linuxPackages_latest;
    nix.settings.experimental-features = [ "nix-command" "flakes" ]; # as jobs expect of the host
    networking.enableIPv6 = false; # QEMU's user network has no IPv6 route to the internet.
  };

  testScript = ''
    host.wait_for_unit("multi-user.target")
    host.wait_until_succeeds("curl -fsS -o /dev/null https://github.com/robots.txt", timeout=120)

    with subtest("extra packages are commands of the job"):
        host.succeed(". /etc/ephemeral-runner/runner.conf; test -x $JOB_ROOT/usr/bin/hello")

    with subtest("the CLI and GUI roots are accepted once per configuration"):
        host.succeed("gh-runner-accept >&2", timeout=1500)
        host.succeed("gh-runner-accept | grep -q 'already accepted'")

    with subtest("nothing is left behind"):
        host.succeed("test -z \"$(ls -A /var/lib/gh-runner/slots)\"")
        host.succeed("test -z \"$(ls -A /w)\"")
        host.fail("ip -o link | grep -q ': gv'")
  '';
}
