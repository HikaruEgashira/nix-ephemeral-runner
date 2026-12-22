# Evaluation-time checks of nix/lib.nix: the label table and the derived values.
{ pkgs, erlib }:
let
  inherit (pkgs) lib;
  cfg = {
    labelPrefix = "self-";
    labelOs = "ubuntu-2404";
    sizes = [ 2 4 ];
    memPerVcpuGiB = 2;
    reservePerVcpuGiB = 1;
    growthPerVcpuGiB = 2;
    shared = {
      enable = true;
      reserveGiB = 1;
      cpuWeight = 50;
    };
    gui = {
      enable = true;
      sizes = [ 4 ];
    };
    agent = {
      sizes = [ 2 ];
      memMaxGiB = 6;
      reserveGiB = 2;
      growthGiB = 6;
      cpuWeight = 20;
    };
    memory = {
      budgetGiB = 44;
      highMarginGiB = 4;
    };
    network.prefix = "10.201";
    stateDir = "/state";
  };
  sizes = erlib.sizes cfg;
  byLabel = lib.listToAttrs (map (s: lib.nameValuePair s.label s) sizes);
  expect = name: actual: expected: {
    inherit name;
    ok = actual == expected;
    msg = "${name}: expected ${builtins.toJSON expected}, got ${builtins.toJSON actual}";
  };
  results = [
    (expect "labels" (erlib.labels cfg) [
      "self-2vcpu-ubuntu-2404"
      "self-4vcpu-ubuntu-2404"
      "self-4vcpu-ubuntu-2404-gui"
      "self-2vcpu-ubuntu-2404-agent"
    ])
    (expect "shared 2c" (with byLabel."self-2vcpu-ubuntu-2404"; [ shared reserveGiB cpuQuotaPercent ]) [ true 1 200 ])
    (expect "dedicated 4c" (with byLabel."self-4vcpu-ubuntu-2404"; [ shared memMaxGiB reserveGiB ]) [ false 8 4 ])
    (expect "agent" (with byLabel."self-2vcpu-ubuntu-2404-agent"; [ kind memMaxGiB cpuWeight ]) [ "agent" 6 20 ])
    (expect "slice" (erlib.slice cfg) {
      memoryHighGiB = 40;
      memoryMaxGiB = 44;
    })
    # The names pnpm reads (up to 10, since 11): without them each job fills its own store.
    (expect "pnpm store" (with erlib.cacheEnv cfg; [ npm_config_store_dir pnpm_config_store_dir ]) [
      "/state/cache/pnpm-store"
      "/state/cache/pnpm-store"
    ])
    (expect "service address" (erlib.network cfg).serviceAddress "10.201.0.1")
  ];
  failed = builtins.filter (r: !r.ok) results;
in
if failed == [ ] then
  pkgs.runCommand "lib-tests" { } "touch $out"
else
  throw (lib.concatMapStringsSep "\n" (r: r.msg) failed)
