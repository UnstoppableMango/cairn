{
  description = "A Kubernetes distribution built on Nix and clan";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs?ref=nixos-unstable";
    # The stable release the single-node VM test also runs on, so a module that
    # drifts between branches fails here before a stable consumer picks it up.
    nixpkgs-stable.url = "github:nixos/nixpkgs?ref=nixos-26.11";
    systems.url = "github:UnstoppableMango/nix-systems";

    flake-parts = {
      url = "github:hercules-ci/flake-parts";
      inputs.nixpkgs-lib.follows = "nixpkgs";
    };

    treefmt-nix = {
      url = "github:numtide/treefmt-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    clan-core = {
      url = "https://git.clan.lol/clan/clan-core/archive/26.05.tar.gz";
      inputs = {
        nixpkgs.follows = "nixpkgs";
        systems.follows = "systems";
        flake-parts.follows = "flake-parts";
        treefmt-nix.follows = "treefmt-nix";
      };
    };

    a2b = {
      url = "github:UnstoppableMango/a2b";
      inputs = {
        nixpkgs.follows = "nixpkgs";
        systems.follows = "systems";
        flake-parts.follows = "flake-parts";
        treefmt-nix.follows = "treefmt-nix";
      };
    };

    kubepkgs = {
      url = "github:unmango/kubepkgs";
      inputs = {
        nixpkgs.follows = "nixpkgs";
        systems.follows = "systems";
        flake-parts.follows = "flake-parts";
        treefmt-nix.follows = "treefmt-nix";
      };
    };

    inoculant = {
      url = "github:UnstoppableMango/inoculant";
      inputs = {
        nixpkgs.follows = "nixpkgs";
        systems.follows = "systems";
        flake-parts.follows = "flake-parts";
        treefmt-nix.follows = "treefmt-nix";
        gomod2nix.follows = "a2b/mangopkgs/gomod2nix";
        nix2container.follows = "a2b/mangopkgs/nix2container";
      };
    };

    # nix-snapshotter's package.nix takes it, and nixpkgs does not pass it.
    globset = {
      url = "github:pdtpartners/globset";
      inputs.nixpkgs-lib.follows = "nixpkgs";
    };
  };

  outputs =
    inputs@{ flake-parts, ... }:
    let
      cairnFlakeModule = import ./flakeModules/default.nix {
        inherit (inputs) clan-core;
      };
    in
    flake-parts.lib.mkFlake { inherit inputs; } (
      { config, lib, ... }:
      let
        cairnLib = import ./lib { inherit lib; };
      in
      {
        systems = import inputs.systems;

        imports = with inputs; [
          treefmt-nix.flakeModule
          flake-parts.flakeModules.modules
          flake-parts.flakeModules.flakeModules
          cairnFlakeModule
          clan-core.flakeModules.testModule
        ];

        flake.flakeModules.default = cairnFlakeModule;
        flake.lib = cairnLib;

        # The Hercules builder has no KVM, so the VM tests run emulated there
        # and time out. GitHub Actions runs them with KVM.
        flake.herculesCI =
          let
            ciSystems = import "${inputs.systems}/ci.nix";
            forCi = f: lib.genAttrs ciSystems f;
          in
          {
            inherit ciSystems;
            onPush.default.outputs = {
              checks = forCi (
                system:
                removeAttrs config.flake.checks.${system} (
                  lib.attrNames config.allSystems.${system}.clan.nixosTests ++ [ "single-node-cluster-stable" ]
                )
              );
              packages = forCi (system: config.flake.packages.${system});
              devShells = forCi (system: config.flake.devShells.${system});
              formatter = forCi (system: config.flake.formatter.${system});
            };
          };

        clan = {
          imports = [
            (lib.modules.importApply ./clan.nix {
              inherit cairnLib;
              inherit (inputs) inoculant a2b kubepkgs;
            })
          ];
        };

        perSystem =
          {
            pkgs,
            self',
            system,
            ...
          }:
          let
            # The services both VM tests boot.
            cairnModules = lib.getAttrs [
              "@UnstoppableMango/pki"
              "@UnstoppableMango/etcd"
              "@UnstoppableMango/apiserver"
              "@UnstoppableMango/kubelet"
              "@UnstoppableMango/network"
              "@UnstoppableMango/kubeconfig"
              "@UnstoppableMango/inoculant"
              "@UnstoppableMango/coredns"
              "@UnstoppableMango/metrics-server"
            ] config.flake.clan.modules;
          in
          {
            devShells.default = pkgs.mkShellNoCC {
              packages = with pkgs; [
                gnumake
                nixfmt
              ];
            };

            clan.nixosTests.single-node-cluster = import ./examples/single-node/tests/vm/default.nix {
              inherit cairnModules;
            };

            # The same test on nixpkgs-stable. clan.nixosTests evaluates its
            # nodes with clan-core's nixpkgs, which follows ours, so this calls
            # clan's test module through the stable NixOS test framework. It
            # sits in its own module because `checks.*` is set below.
            imports = [
              {
                checks = lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
                  single-node-cluster-stable = (import "${inputs.nixpkgs-stable}/nixos/lib" { }).runTest {
                    imports = [
                      inputs.clan-core.modules.nixosTest.clanTest
                      (import ./examples/single-node/tests/vm/default.nix { inherit cairnModules; })
                    ];
                    name = lib.mkForce "single-node-cluster-stable";
                    hostPkgs = inputs.nixpkgs-stable.legacyPackages.${system};
                    clanSettings.nixpkgs = inputs.nixpkgs-stable;
                    defaults._module.args.clan-core = inputs.clan-core;
                    # clan's helper library, rebuilt with the stable driver's
                    # Python instead of the one clan-core builds it with.
                    extraPythonPackages =
                      let
                        testLib = inputs.clan-core.legacyPackages.${system}.nixosTestLib;
                      in
                      lib.mkForce (p: [
                        (p.buildPythonPackage {
                          inherit (testLib)
                            pname
                            version
                            src
                            postPatch
                            ;
                          format = "pyproject";
                          nativeBuildInputs = [
                            p.setuptools
                            p.wheel
                          ];
                          doCheck = false;
                        })
                      ]);
                  };
                };
              }
            ];

            # Pods running straight off the node's nix store and building
            # through its nix-daemon; see the test for what it settles.
            clan.nixosTests.nix-snapshotter = import ./examples/single-node/tests/nix-snapshotter/default.nix {
              inherit cairnModules;
              inherit (inputs) globset;
            };

            checks.consumer-services = import ./checks/consumer-services.nix {
              inherit pkgs;
              inherit (inputs) clan-core nixpkgs;
              cairnModules = config.flake.clan.modules;
            };

            # Coverage for the `cairn.clusters` flake-module interface, which
            # nothing else in CI exercises (see checks/flake-module.nix).
            checks.flake-module = import ./checks/flake-module.nix {
              inherit lib pkgs;
              inherit (inputs) clan-core nixpkgs kubepkgs;
              inherit (self'.packages) cairn-upgrade;
              cairnModules = config.flake.clan.modules;
            };

            # Coverage for a machine running etcd without the apiserver, and
            # the reverse, which both examples co-locate (see
            # checks/split-topology.nix).
            checks.split-topology = import ./checks/split-topology.nix {
              inherit lib pkgs;
              inherit (inputs) clan-core nixpkgs;
              cairnModules = config.flake.clan.modules;
            };

            # Coverage for etcd's `autoJoin` and `removedMembers`, whose root
            # prefix and endpoint exclusion fail only at runtime (see
            # checks/etcd-autojoin.nix).
            checks.etcd-autojoin = import ./checks/etcd-autojoin.nix {
              inherit lib pkgs;
              inherit (inputs) clan-core nixpkgs;
              cairnModules = config.flake.clan.modules;
            };

            # Coverage for the hand-authored addon manifests, which the VM
            # test cannot reach (see checks/addon-manifests.nix).
            checks.addon-manifests = import ./checks/addon-manifests.nix {
              inherit lib pkgs;
            };

            treefmt = {
              programs = {
                nixfmt.enable = true;
                gofmt.enable = true;
                mdformat.enable = true;
                yamlfmt.enable = true;
                jsonfmt.enable = true;
                mbake = {
                  enable = true;
                  settings.ensure_final_newline = true;
                };
              };

              settings.formatter.mdformat.excludes = [
                ".agents/skills/**"
                ".claude/skills/**"
              ];
            };
          };
      }
    );
}
