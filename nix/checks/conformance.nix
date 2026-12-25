# The conformance VM test twice over: a subset as a flake check, and the whole
# suite as `legacyPackages.conformance`, which neither `nix flake check` nor
# Hercules builds.
{ kubepkgs, cairnModules }:
{ config, ... }:
{
  clan.nixosTests.conformance = {
    imports = [
      (import ../../examples/single-node/tests/conformance/default.nix {
        inherit cairnModules kubepkgs;
      })
    ];
    conformance.labels = "Conformance && sig-network";
  };

  legacyPackages.conformance = config.checks.conformance.extend {
    modules = [
      (
        { lib, ... }:
        {
          conformance.labels = lib.mkForce "Conformance";
          globalTimeout = 6 * 60 * 60;
          nodes.node1.virtualisation = {
            cores = 4;
            memorySize = lib.mkOverride 40 8192;
          };
        }
      )
    ];
  };
}
