{ kubepkgs }:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.cluster.cairn.coredns;

  ports = import ./ports.nix;

  release = import ../releases.nix { inherit kubepkgs; };

  v = config.cluster.cairn.kubernetesVersion;

  seededImage = import ../seeded-image.nix;
in
{
  imports = [ ../version.nix ];

  options.cluster.cairn.coredns = {
    nodeNames = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      description = ''
        Hostnames of the nodes CoreDNS may be scheduled onto, as
        `kubernetes.io/hostname` node affinity on the Deployment. These must
        be machines running a kubelet, which need not be the machines this
        role is assigned to. The manifest tolerates the control-plane and
        unschedulable taints, so control-plane nodes are valid entries.
      '';
    };

    serviceClusterIpRange = lib.mkOption {
      type = lib.types.str;
      default = "10.0.0.0/24";
      description = ''
        Service CIDR the cluster's apiserver serves, which `clusterIp` is
        derived from. Read here rather than off the local apiserver's own
        `services.kubernetes.apiserver.serviceClusterIpRange`, since the
        machine bootstrapping CoreDNS need not be running an apiserver.
        Keep it consistent with the apiserver's range.
      '';
    };

    clusterIp = lib.mkOption {
      type = lib.types.str;
      default =
        (lib.concatStringsSep "." (lib.take 3 (lib.splitString "." cfg.serviceClusterIpRange))) + ".254";
      defaultText = lib.literalMD "the `.254` address of `serviceClusterIpRange`";
      description = "ClusterIP assigned to the kube-dns Service.";
    };

    clusterDomain = lib.mkOption {
      type = lib.types.str;
      default = "cluster.local";
      description = "Cluster domain CoreDNS serves.";
    };

    replicas = lib.mkOption {
      type = lib.types.int;
      default = 2;
      description = "Number of CoreDNS pod replicas.";
    };

    forwardZones = lib.mkOption {
      type = lib.types.addCheck (lib.types.attrsOf (lib.types.nonEmptyListOf lib.types.str)) (
        zones: !(zones ? ".")
      );
      default = { };
      example = {
        "home.lan" = [ "192.168.1.53" ];
      };
      description = ''
        Zones CoreDNS forwards to their own resolvers instead of the public
        ones, such as a LAN domain served by a resolver outside the cluster.
        Ignored when `corefile` is set.
      '';
    };

    corefile = lib.mkOption {
      type = lib.types.str;
      default =
        lib.concatStrings (
          lib.mapAttrsToList (zone: servers: ''
            ${zone}:${toString ports.dns} {
              errors
              forward . ${lib.concatStringsSep " " servers}
              cache 30
            }
          '') cfg.forwardZones
        )
        + ''
          .:${toString ports.dns} {
            errors
            health :${toString ports.health}
            kubernetes ${cfg.clusterDomain} in-addr.arpa ip6.arpa {
              pods insecure
              fallthrough in-addr.arpa ip6.arpa
            }
            forward . 1.1.1.1 1.0.0.1
            cache 30
            loop
            reload
            loadbalance
          }'';
      description = "CoreDNS Corefile contents.";
    };

    # kubeadm ties a CoreDNS version to each Kubernetes minor, so a pinned
    # cluster takes that minor's CoreDNS from kubepkgs rather than whatever
    # nixpkgs is locked to. Unpinned, it follows nixpkgs like the rest of the
    # machine.
    package = lib.mkOption {
      type = lib.types.package;
      default =
        if v != null then
          (release {
            inherit lib pkgs;
            version = v;
          }).deps.coredns
        else
          pkgs.coredns;
      defaultText = lib.literalMD "CoreDNS from the cluster's pinned kubepkgs minor, or `pkgs.coredns` when nothing is pinned";
      description = "CoreDNS build the container image is made from.";
    };

    image = lib.mkOption {
      type = lib.types.package;
      default = pkgs.dockerTools.buildImage {
        name = "coredns";
        config.Entrypoint = [ "${cfg.package}/bin/coredns" ];
      };
      defaultText = lib.literalMD "an image wrapping `package`";
      description = "Docker image seeded for the CoreDNS container.";
    };
  };

  config = {
    services.kubernetes.addons.dns.enable = false;

    # Kubelet settings, so they only apply where a kubelet runs. A machine
    # that only bootstraps the manifests has no image to seed and no kubelet
    # to point at CoreDNS.
    services.kubernetes.kubelet = lib.mkIf config.services.kubernetes.kubelet.enable {
      seedDockerImages = [ cfg.image ];
      clusterDns = lib.mkDefault [ cfg.clusterIp ];
    };

    services.kubernetes.inoculant = {
      enable = true;

      # Advertises the seeded tag where the image is seeded, which the
      # Deployment's node affinity requires; see ../seeded-image.nix.
      nodeLabels = lib.mkIf config.services.kubernetes.kubelet.enable {
        ${seededImage.label "coredns"} = cfg.image.imageTag;
      };
      manifests = import ./manifests.nix {
        inherit (cfg)
          clusterIp
          corefile
          replicas
          image
          nodeNames
          ;
      };
    };
  };
}
