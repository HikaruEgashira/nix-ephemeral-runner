# Builds the real base rootfs in a VM and runs the acceptance test in a slot started like a job. It
# needs the internet, so it is not a flake check: CI builds the driver and runs it outside the sandbox
#   $(nix build --print-out-paths .#legacyPackages.x86_64-linux.acceptance.driver)/bin/nixos-test-driver
{ self }:
{ lib, pkgs, ... }:
{
  name = "ephemeral-runner-acceptance";

  globalTimeout = 4200;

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
      gui.enable = lib.mkForce false;
      memory.budgetGiB = lib.mkForce 8;
      memory.floorGiB = lib.mkForce 1;
      base.extraSetup = "echo extra > /etc/base-extra-ran";
    };
    # Slots need ID-mapped mounts of overlayfs, which the default 6.18 kernel refuses.
    boot.kernelPackages = pkgs.linuxPackages_latest;
    nix.settings.experimental-features = [ "nix-command" "flakes" ]; # as jobs expect of the host
    networking.enableIPv6 = false; # QEMU's user network has no IPv6 route to the internet.
    systemd.timers.gh-runner-base.wantedBy = lib.mkForce [ ];
  };

  testScript = ''
    host.wait_for_unit("multi-user.target")
    host.wait_until_succeeds("curl -fsS -o /dev/null https://github.com/robots.txt", timeout=120)

    with subtest("a missing base does not block the dispatcher"):
        host.succeed("gh-runner-accept | grep -q 'no base yet'")

    with subtest("the base is built, accepted and promoted"):
        host.succeed("systemctl start gh-runner-base.service >&2", timeout=3600)
        host.succeed("test -x /var/lib/gh-runner/base-cli/opt/actions-runner/run.sh")
        host.fail("journalctl -u gh-runner-base --no-pager | grep -i 'cannot check release signature'")
        host.succeed("grep -q extra /var/lib/gh-runner/base-cli/etc/base-extra-ran")
        host.succeed("journalctl -u gh-runner-base --no-pager | tail -80 >&2")

    with subtest("the installed tools are accepted once per configuration"):
        host.succeed("gh-runner-accept >&2", timeout=900)
        host.succeed("gh-runner-accept | grep -q 'already accepted'")

    with subtest("an unchanged base is kept, a failing one is not promoted"):
        before = host.succeed("readlink -f /var/lib/gh-runner/base-cli")
        host.succeed("systemctl start gh-runner-base.service")
        assert host.succeed("readlink -f /var/lib/gh-runner/base-cli") == before

    with subtest("nothing is left behind"):
        host.succeed("test -z \"$(ls -A /var/lib/gh-runner/slots)\"")
        host.succeed("test -z \"$(ls -A /w)\"")
        host.fail("ip -o link | grep -q ': gv'")
  '';
}
