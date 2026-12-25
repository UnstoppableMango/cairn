# The conformance VM test as `legacyPackages`, which neither `nix flake check`
# nor Hercules builds: the whole suite, and the sig-network specs alone for a
# run short enough for every PR.
{ inputs, cairnModules }:
{ lib, pkgs, ... }:
let
  conformance = (import "${inputs.nixpkgs}/nixos/lib" { }).runTest {
    imports = [
      inputs.clan-core.modules.nixosTest.clanTest
      (import ../../examples/single-node/tests/conformance/default.nix {
        inherit cairnModules;
        inherit (inputs) kubepkgs;
      })
    ];
    hostPkgs = pkgs;
    defaults._module.args.clan-core = inputs.clan-core;
    conformance.labels = "Conformance";
    globalTimeout = 6 * 60 * 60;
  };
in
{
  # The image hash is of the amd64 images.
  legacyPackages = lib.optionalAttrs (pkgs.stdenv.hostPlatform.system == "x86_64-linux") {
    inherit conformance;
    conformance-network = conformance.extend {
      modules = [
        (
          { lib, ... }:
          {
            conformance.labels = lib.mkForce "Conformance && sig-network";
          }
        )
      ];
    };
  };
}
