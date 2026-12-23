{ kubepkgs }:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.cluster.cairn.kubeStateMetrics;

  release = import ../releases.nix { inherit kubepkgs; };

  seededImage = import ../seeded-image.nix;

  v = config.cluster.cairn.kubernetesVersion;

  # As with metrics-server, nixpkgs' build is not versioned against a
  # Kubernetes minor, so an unpinned cluster takes kubepkgs' newest.
  sigs =
    (release {
      inherit lib pkgs;
      version = if v != null then v else "latest";
    }).sigs;
in
{
  imports = [ ../version.nix ];

  options.cluster.cairn.kubeStateMetrics = {
    nodeNames = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      description = ''
        Hostnames of the nodes kube-state-metrics may be scheduled onto, as
        `kubernetes.io/hostname` node affinity on the Deployment. These must
        be machines running a kubelet, since that is where the image is
        seeded.
      '';
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = sigs.kube-state-metrics;
      defaultText = lib.literalMD "kube-state-metrics from the cluster's pinned kubepkgs minor";
      description = "kube-state-metrics build the container image is made from.";
    };

    image = lib.mkOption {
      type = lib.types.package;
      default = pkgs.dockerTools.buildImage {
        name = "kube-state-metrics";
        tag = cfg.package.version;
        config = {
          Entrypoint = [ "${cfg.package}/bin/kube-state-metrics" ];
          User = "65534";
        };
      };
      defaultText = lib.literalMD "an image wrapping `package`";
      description = "Docker image seeded for the kube-state-metrics container.";
    };

    replicas = lib.mkOption {
      type = lib.types.int;
      default = 1;
      description = ''
        Number of kube-state-metrics pod replicas. Each replica serves every
        series, so a scraper behind the Service sees duplicates unless it
        deduplicates.
      '';
    };

    extraArgs = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "--resources=pods,deployments" ];
      description = "Extra arguments appended to the kube-state-metrics container's command line.";
    };
  };

  config = {
    services.kubernetes.kubelet = lib.mkIf config.services.kubernetes.kubelet.enable {
      seedDockerImages = [ cfg.image ];
    };

    services.kubernetes.inoculant = {
      enable = true;

      nodeLabels = lib.mkIf config.services.kubernetes.kubelet.enable {
        ${seededImage.label "kube-state-metrics"} = cfg.image.imageTag;
      };

      # The ClusterRoleBinding references the ClusterRole shipped alongside
      # it, so inoculant's GVK-scoped RBAC already covers the bind.
      manifests = import ./manifests.nix {
        inherit (cfg)
          image
          nodeNames
          replicas
          extraArgs
          ;
      };
    };
  };
}
