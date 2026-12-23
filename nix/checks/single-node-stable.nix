# The single-node VM test on nixpkgs-stable. clan.nixosTests evaluates its
# nodes with clan-core's nixpkgs, which follows cairn's, so this calls clan's
# test module through the stable NixOS test framework instead.
{ inputs, cairnModules }:
{
  lib,
  pkgs,
  system,
  ...
}:
let
  stable = inputs.nixpkgs-stable;
  testLib = inputs.clan-core.legacyPackages.${system}.nixosTestLib;
in
{
  checks = lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
    single-node-cluster-stable = (import "${stable}/nixos/lib" { }).runTest {
      imports = [
        inputs.clan-core.modules.nixosTest.clanTest
        (import ../../examples/single-node/tests/vm/default.nix { inherit cairnModules; })
      ];
      name = lib.mkForce "single-node-cluster-stable";
      hostPkgs = stable.legacyPackages.${system};
      clanSettings.nixpkgs = stable;
      defaults._module.args.clan-core = inputs.clan-core;
      # clan-core builds its helper library with its own Python, which the
      # stable test driver refuses, so rebuild it with the driver's.
      extraPythonPackages = lib.mkForce (p: [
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
