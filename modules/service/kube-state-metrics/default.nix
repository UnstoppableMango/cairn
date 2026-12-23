{ cairnLib, kubepkgs }:
{ lib, ... }:
let
  controlPlane = lib.modules.importApply ./control-plane.nix { inherit kubepkgs; };
in
{
  _class = "clan.service";
  manifest.name = "kube-state-metrics";
  manifest.readme = builtins.readFile ./README.md;

  roles.control-plane = {
    description = "Bootstraps kube-state-metrics manifests via inoculant.";

    interface =
      { lib, ... }:
      {
        options = {
          inherit (cairnLib.options) kubernetesVersion;
        };
      };

    perInstance =
      { settings, roles, ... }:
      {
        nixosModule = {
          imports = [ controlPlane ];
          cluster.cairn = {
            inherit (settings) kubernetesVersion;
            # Same default as metrics-server.
            kubeStateMetrics.nodeNames = lib.mkDefault (lib.attrNames roles.control-plane.machines);
          };
        };
      };
  };
}
