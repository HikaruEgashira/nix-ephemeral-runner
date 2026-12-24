{
  description = "Ephemeral, per-job GitHub Actions self-hosted runners on NixOS";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs }:
    let
      inherit (nixpkgs) lib;
      systems = [ "x86_64-linux" ];
      forAll = f: lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
      # The dispatcher config the example host renders (the Rust tests' fixture).
      exampleHost =
        system:
        lib.nixosSystem {
          inherit system;
          modules = [
            self.nixosModules.default
            ./nix/tests/example.nix
            {
              boot.isContainer = true;
              system.stateVersion = "25.11";
            }
          ];
        };
      exampleConfig = system: (exampleHost system).config.environment.etc."ephemeral-runner/config.json".source;
    in
    {
      lib = import ./nix/lib.nix { inherit lib; };

      overlays.default = final: _prev: {
        nix-ephemeral-runner = final.callPackage ./nix/package.nix { };
      };

      nixosModules.default =
        { lib, ... }:
        {
          imports = [ ./nix/module.nix ];
          # The commit of this flake; a dirty tree has none.
          services.ephemeral-runner.metrics.revision = lib.mkDefault (self.rev or null);
        };

      # `nix eval --json .#legacyPackages.x86_64-linux.exampleConfig > nix/tests/config.json` regenerates the fixture.
      legacyPackages = forAll (pkgs: {
        exampleConfig = self.lib.dispatcherConfig {
          cfg = (exampleHost pkgs.stdenv.hostPlatform.system).config.services.ephemeral-runner;
          slot = "gh-runner-slot";
        };
        acceptance = pkgs.testers.runNixOSTest (import ./nix/tests/acceptance.nix { inherit self; });
      });

      packages = forAll (pkgs: {
        default = pkgs.callPackage ./nix/package.nix { };
        example-config = exampleConfig pkgs.stdenv.hostPlatform.system;
        formal-check = pkgs.callPackage ./formal/check.nix { };
      });

      checks = forAll (pkgs: {
        package = self.packages.${pkgs.stdenv.hostPlatform.system}.default;
        config-fixture = pkgs.runCommand "config-fixture" { nativeBuildInputs = [ pkgs.jq ]; } ''
          diff <(jq -S 'del(.paths.slot)' ${exampleConfig pkgs.stdenv.hostPlatform.system}) <(jq -S 'del(.paths.slot)' ${./nix/tests/config.json})
          touch $out
        '';
        lib = import ./nix/tests/lib.nix {
          inherit pkgs;
          erlib = self.lib;
        };
        vm = pkgs.testers.runNixOSTest (import ./nix/tests/vm.nix { inherit self; });
      });

      formatter = forAll (pkgs: pkgs.nixfmt-rfc-style);

      devShells = forAll (pkgs: {
        default = pkgs.mkShell {
          packages = with pkgs; [
            cargo
            rustc
            clippy
            rustfmt
            shellcheck
            nodejs
            opentofu
          ];
        };
      });
    };
}
