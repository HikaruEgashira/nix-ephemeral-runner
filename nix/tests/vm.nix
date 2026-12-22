# NixOS VM test of the host side: the module's units and slice, the job network, the dispatcher's
# admission on a saved queue, and the syscall tools. Booting a real job needs the Ubuntu base rootfs
# from the network and is outside this test (see the Roadmap in README.md).
{ self }:
{ lib, ... }:
{
  name = "ephemeral-runner";

  nodes.host =
    { lib, ... }:
    {
      imports = [
        self.nixosModules.default
        ./example.nix
      ];
      virtualisation.memorySize = 4096;
      virtualisation.cores = 4;
      services.ephemeral-runner = {
        cpus = lib.mkForce (lib.range 0 3);
        sizes = lib.mkForce [
          2
          4
        ];
        agent.sizes = lib.mkForce [ 2 ];
        memory.floorGiB = lib.mkForce 1;
        mirror.enable = false;
      };
      # No network in the VM: do not build the base rootfs.
      systemd.timers.gh-runner-base.wantedBy = lib.mkForce [ ];
    };

  testScript = ''
    import json

    host.wait_for_unit("multi-user.target")
    host.wait_for_unit("gh-runner-netns.service")

    with subtest("job network"):
        host.succeed("ip -4 addr show gh-svc | grep -q 'inet 10.201.0.1/32'")
        host.succeed("iptables -S GH-JOB-IN | grep -q -- '-d 10.201.0.1/32 -p tcp -m tcp --dport 5000 -j ACCEPT'")
        host.succeed("iptables -S GH-JOB-OUT | grep -q -- '-d 192.168.0.0/16 -j REJECT'")
        host.succeed("iptables -t nat -S POSTROUTING | grep -q -- '-s 10.201.0.0/16 ! -d 10.201.0.0/16 -j MASQUERADE'")
        out = host.succeed("gh-runner-jobnet up 0000abcd").strip()
        addr, gw = out.split()
        assert addr.startswith("10.201.") and addr.endswith("/30"), out
        host.succeed("ip link show gv0000abcd")
        host.succeed("gh-runner-jobnet down 0000abcd")
        host.fail("ip link show gv0000abcd")

    with subtest("slice limits come from the module"):
        host.succeed("systemctl start ghrunner.slice")
        assert host.succeed("systemctl show ghrunner.slice -p MemoryMax --value").strip() == str(44 * 1024**3)
        assert host.succeed("systemctl show ghrunner.slice -p MemoryHigh --value").strip() == str(40 * 1024**3)
        assert host.succeed("systemctl show ghrunner.slice -p IOWeight --value").strip() == "50"
        assert host.succeed("cat /sys/fs/cgroup/ghrunner.slice/io.weight").splitlines()[0] == "default 50"

    with subtest("a job unit gets its IO weight in the slice"):
        # The dispatcher starts its real unit; a stand-in for the slot, which needs a base, prints the
        # unit's cgroup and weight.
        host.succeed(
            "printf '%s\\n' '#!/bin/sh' '[ \"$1\" = cleanup ] && exit 0' 'c=$(cut -d: -f3 /proc/self/cgroup); echo \"$c\"; cat \"/sys/fs/cgroup$c/io.weight\"' > /tmp/slot",
            "chmod +x /tmp/slot",
            "sed 's|\"slot\": *\"[^\"]*\"|\"slot\": \"/tmp/slot\"|' /etc/ephemeral-runner/config.json > /tmp/slot.json",
        )
        out = host.succeed("gh-runner-dispatcher slot-test --config /tmp/slot.json --script /dev/null --base /").splitlines()
        assert out[0].startswith("/ghrunner.slice/gh-job-cli-2c-sync"), out
        assert out[1] == "default 100", out

    with subtest("a finished job's writes are recorded per place before the slot is deleted"):
        # The dispatcher's unit with the real cleanup; a stand-in for the job writes known amounts.
        host.succeed(
            "cat > /tmp/slot-writes <<'EOF'\n"
            "#!/bin/sh\n"
            "if [ \"$1\" = cleanup ]; then exec gh-runner-slot \"$@\"; fi\n"
            "set -e\n"
            "id=''${2##*-}; s=/var/lib/gh-runner/slots/$2\n"
            "mkdir -p $s/upper $s/tmp $s/docker /w/$id\n"
            "ln -sT $2 /var/lib/gh-runner/slots/.owner-$id\n"
            "fill() { dd if=/dev/urandom of=$1 bs=1M count=$2 conv=fsync status=none; }\n"
            "fill $s/upper/secret-name 1; fill /w/$id/secret-name 2; fill $s/tmp/secret-name 3; fill $s/docker/secret-name 4\n"
            "EOF\n"
            "chmod +x /tmp/slot-writes",
            "sed 's|\"slot\": *\"[^\"]*\"|\"slot\": \"/tmp/slot-writes\"|' /etc/ephemeral-runner/config.json > /tmp/slot-writes.json",
        )
        out = host.succeed("gh-runner-dispatcher slot-test --config /tmp/slot-writes.json --script /dev/null --base /")
        assert "secret-name" not in out, out
        usage = json.loads(next(l for l in out.splitlines() if "slot_usage" in l))
        assert usage["unit"].startswith("gh-job-cli-2c-sync"), usage
        for place, mib in {"rootfs": 1, "work": 2, "tmp": 3, "docker": 4}.items():
            assert mib * 2**20 <= usage["used"][place] < (mib + 1) * 2**20, usage
        assert max(usage["written"].values()) >= 10 * 2**20, usage
        host.succeed("test -z \"$(ls -A /var/lib/gh-runner/slots)\" && test -z \"$(ls -A /w)\"")

    with subtest("rendered configuration"):
        host.succeed("gh-runner-dispatcher check-config /etc/ephemeral-runner/config.json")
        conf = json.loads(host.succeed("cat /etc/ephemeral-runner/config.json"))
        labels = [s["label"] for s in conf["sizes"]]
        assert labels == ["self-2vcpu-ubuntu-2404", "self-4vcpu-ubuntu-2404", "self-4vcpu-ubuntu-2404-gui", "self-2vcpu-ubuntu-2404-agent"], labels
        host.succeed("grep -q '^SERVICE_ADDR=10.201.0.1$' /etc/ephemeral-runner/runner.conf")
        host.succeed("grep -q '^npm_config_cache=/var/lib/gh-runner/cache/npm$' /etc/ephemeral-runner/cache.env")
        host.succeed("grep -q '^npm_config_store_dir=/var/lib/gh-runner/cache/pnpm-store$' /etc/ephemeral-runner/cache.env")

    with subtest("admission on a saved queue"):
        def pending(job, label, repo="acme/app"):
            return {"repo": repo, "job_id": job, "label": label, "branch": "main", "first_seen": job}
        queue = {
            "version": 1,
            "runners": {},
            "finished": {},
            "pending": {
                "acme/app#1": pending(1, "self-2vcpu-ubuntu-2404"),
                "acme/app#2": pending(2, "self-4vcpu-ubuntu-2404"),
                "acme/app#3": pending(3, "self-4vcpu-ubuntu-2404"),
                "stranger/app#4": pending(4, "self-2vcpu-ubuntu-2404", repo="stranger/app"),
            },
        }
        host.succeed(f"echo '{json.dumps(queue)}' > /tmp/queue.json")
        # Booting reads a lot; on a slow disk its IO pressure alone would refuse every job.
        host.wait_until_succeeds("awk '/^full/ { sub(\"avg10=\", \"\", $2); exit !($2 < 1) }' /proc/pressure/io", timeout=120)
        plan = json.loads(host.succeed("gh-runner-dispatcher plan --config /etc/ephemeral-runner/config.json --state /tmp/queue.json"))
        print(plan)
        by_job = {d["job_id"]: d for d in plan["decisions"]}
        assert by_job[1]["start"], plan
        # 4 CPUs in the pool: the second dedicated 4-vCPU job cannot get CPUs, or the 4 GiB VM's
        # floor refuses it first.
        assert not by_job[3]["start"], plan
        assert by_job[3]["reason"] in ("Cpu", "Floor", "Slice"), plan

    with subtest("work folders"):
        host.succeed("mkdir -p /tmp/w")
        assert host.succeed("gh-runner-worktree create 0000abcd /tmp/w").strip() == "directory"
        assert host.succeed("stat -c %a /tmp/w/0000abcd").strip() == "700"
        host.fail("gh-runner-worktree create ../etc0 /tmp/w")
        assert host.succeed("gh-runner-worktree destroy 0000abcd /tmp/w").strip() == "directory"
        assert host.succeed("gh-runner-worktree destroy 0000abcd /tmp/w").strip() == "absent"

    with subtest("cache partitions"):
        part = host.succeed("gh-runner-cache-part /var/lib/gh-runner/cache /var/lib/gh-runner acme pr").strip()
        assert part == "/var/lib/gh-runner/cache/sealed/acme/pr", part
        assert host.succeed(f"stat -c %a {part}").strip() == "700"
        host.succeed(f"test -d {part}/data/npm && test -d {part}/home")
        host.fail("gh-runner-cache-part /var/lib/gh-runner/cache /var/lib/gh-runner acme other")
        host.fail("gh-runner-cache-part /var/lib/gh-runner/cache /var/lib/gh-runner '../x' pr")

    with subtest("cache-mount binds only directories under the allowed root"):
        host.succeed("mkdir -p /tmp/target && echo hi > " + part + "/data/probe")
        host.succeed("ln -sfn / /var/lib/gh-runner/cache/sealed/escape")
        host.succeed("systemd-run --unit=probe-ns -p PrivateUsers=yes -p PrivateMounts=yes sleep 300")
        host.wait_until_succeeds("systemctl show -p MainPID --value probe-ns | grep -qv '^0$'")
        pid = host.succeed("systemctl show -p MainPID --value probe-ns").strip()
        host.fail(f"gh-runner-cache-mount {pid} /var/lib/gh-runner/cache/sealed /var/lib/gh-runner/cache/sealed/escape /tmp/target")
        host.succeed(f"gh-runner-cache-mount {pid} /var/lib/gh-runner/cache/sealed {part}/data /tmp/target")
        host.succeed(f"nsenter -t {pid} -m cat /tmp/target/probe | grep -q hi")
        host.fail("test -e /tmp/target/probe")
  '';
}
