{ cairnLib }:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.cluster.cairn;
  pki = cfg.pki;

  flannelKubeconfig = pkgs.writeText "flannel.kubeconfig" (
    cairnLib.kubeconfig.mkKubeconfig {
      ca = pki.ca.cert;
      server = cfg.apiServerURL;
      clusterName = cfg.clusterName;
      userName = "flannel";
      contextName = "flannel@${cfg.clusterName}";
      certFile = pki.certs."flannel-cert".cert;
      keyFile = pki.certs."flannel-cert".key;
    }
  );
in
{
  imports = [ ../cluster.nix ];

  config = {
    cluster.cairn.pki.certs."flannel-cert" = {
      cn = "flannel";
      org = "system:masters";
      profile = "client";
      owner = "root";
    };

    cluster.cairn.pki.certs."kube-proxy-cert" = {
      cn = "system:kube-proxy";
      org = "system:kube-proxy";
      profile = "client";
      owner = "root";
    };

    services.kubernetes.flannel.enable = lib.mkForce false;
    services.flannel = {
      enable = true;
      storageBackend = "kubernetes";
      network = config.services.kubernetes.clusterCidr;
      kubeconfig = flannelKubeconfig;
      nodeName = config.networking.hostName;
    };
    # A conflist, which `cni.config` cannot write, so that `portmap` chains
    # after flannel and a pod's hostPort works. A machine that sets
    # `cni.config` keeps its own configuration.
    services.kubernetes.kubelet.cni.configDir =
      lib.mkIf (config.services.kubernetes.kubelet.cni.config == [ ])
        (
          lib.mkDefault (
            pkgs.writeTextDir "10-flannel.conflist" (
              builtins.toJSON {
                name = "cni0";
                cniVersion = "0.3.1";
                plugins = [
                  {
                    type = "flannel";
                    delegate = {
                      isDefaultGateway = true;
                      hairpinMode = true;
                      bridge = "cni0";
                    };
                  }
                  {
                    type = "portmap";
                    capabilities.portMappings = true;
                  }
                ];
              }
            )
          )
        );
    networking.dhcpcd.denyInterfaces = [
      "cni0*"
      "flannel*"
    ];

    networking.firewall.allowedUDPPorts = [
      8285
      8472
    ];

    boot.kernelModules = [ "br_netfilter" ];

    boot.kernel.sysctl = {
      "net.bridge.bridge-nf-call-iptables" = lib.mkDefault 1;
      "net.bridge.bridge-nf-call-ip6tables" = lib.mkDefault 1;
      "net.ipv4.ip_forward" = lib.mkDefault 1;
    };
  };
}
