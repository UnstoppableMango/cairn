{ cairnLib }:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.cluster.cairn.apiserver;
  pki = config.cluster.cairn.pki;

  # First match wins. Reads and lease renewals are most of the traffic and
  # say little, so only writes and every touch of a credential are kept.
  auditPolicy = pkgs.writeText "audit-policy.json" (
    builtins.toJSON {
      apiVersion = "audit.k8s.io/v1";
      kind = "Policy";
      omitStages = [ "RequestReceived" ];
      rules = [
        {
          level = "Metadata";
          resources = [
            {
              group = "";
              resources = [
                "secrets"
                "configmaps"
                "serviceaccounts/token"
              ];
            }
            {
              group = "authentication.k8s.io";
              resources = [ "tokenreviews" ];
            }
          ];
        }
        {
          level = "None";
          verbs = [
            "get"
            "list"
            "watch"
          ];
        }
        {
          level = "None";
          verbs = [
            "update"
            "patch"
          ];
          resources = [
            {
              group = "coordination.k8s.io";
              resources = [ "leases" ];
            }
          ];
        }
        { level = "Metadata"; }
      ];
    }
  );

  apiserverHosts = [
    config.cluster.cairn.vip
  ]
  ++ (map (n: n.ip) cfg.nodes)
  ++ [
    cfg.serviceClusterIP
    "127.0.0.1"
    "kubernetes"
    "kubernetes.default"
    "kubernetes.default.svc"
    "kubernetes.default.svc.cluster.local"
    "localhost"
  ];
in
{
  imports = [
    ../cluster.nix
    ../etcd-client.nix
  ];

  options.cluster.cairn.apiserver = (import ./options.nix { inherit lib; }) // {
    nodes = cairnLib.options.mkNodes "All apiserver control-plane nodes with their names and IPs.";

    advertiseAddress = lib.mkOption {
      type = lib.types.str;
      description = "IP address this node advertises for the apiserver.";
    };

    etcdEndpoints = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      description = "etcd client endpoints (https://<ip>:2379), from the etcd service's exports.";
    };
  };

  config = {
    cluster.cairn.pki.certs = {
      sa = {
        cn = "service-accounts";
        profile = "client";
        owner = "kubernetes";
      };
      apiserver-cert = {
        cn = "kube-apiserver";
        hosts = apiserverHosts;
        profile = "server";
        owner = "kubernetes";
      };
      apiserver-kubelet-client-cert = {
        cn = "kube-apiserver-kubelet-client";
        org = "system:masters";
        profile = "client";
        owner = "kubernetes";
      };
      controller-manager-cert = {
        cn = "system:kube-controller-manager";
        org = "system:kube-controller-manager";
        profile = "client";
        owner = "kubernetes";
      };
      scheduler-cert = {
        cn = "system:kube-scheduler";
        org = "system:kube-scheduler";
        profile = "client";
        owner = "kubernetes";
      };
      front-proxy-client-cert = {
        cn = "front-proxy-client";
        profile = "client";
        owner = "kubernetes";
      };
    };

    services.kubernetes = {
      roles = [ "master" ];
      masterAddress = config.cluster.cairn.vip;
      apiserverAddress = config.cluster.cairn.apiServerURL;
      easyCerts = false;
      caFile = pki.ca.cert;
      addonManager.enable = false;

      apiserver = {
        inherit (cfg) allowPrivileged;
        advertiseAddress = cfg.advertiseAddress;
        preferredAddressTypes = "InternalIP";
        securePort = cfg.apiserverPort;
        clientCaFile = pki.ca.cert;
        tlsCertFile = pki.certs."apiserver-cert".cert;
        tlsKeyFile = pki.certs."apiserver-cert".key;
        serviceAccountKeyFile = pki.certs."sa".cert;
        serviceAccountSigningKeyFile = pki.certs."sa".key;
        kubeletClientCertFile = pki.certs."apiserver-kubelet-client-cert".cert;
        kubeletClientKeyFile = pki.certs."apiserver-kubelet-client-cert".key;
        proxyClientCertFile = pki.certs."front-proxy-client-cert".cert;
        proxyClientKeyFile = pki.certs."front-proxy-client-cert".key;
        extraOpts = lib.concatStringsSep " " [
          "--requestheader-client-ca-file=${pki.ca.cert}"
          "--requestheader-allowed-names=front-proxy-client"
          "--requestheader-extra-headers-prefix=X-Remote-Extra-"
          "--requestheader-group-headers=X-Remote-Group"
          "--requestheader-username-headers=X-Remote-User"
          "--enable-aggregator-routing=true"
          "--profiling=false"
          "--audit-policy-file=${auditPolicy}"
          "--audit-log-path=/var/log/kubernetes/audit.log"
          "--audit-log-maxage=30"
          "--audit-log-maxbackup=10"
          "--audit-log-maxsize=100"
        ];
        etcd = {
          servers = cfg.etcdEndpoints;
          caFile = pki.ca.cert;
          certFile = pki.certs."etcd-client-cert".cert;
          keyFile = pki.certs."etcd-client-cert".key;
        };
      };

      controllerManager = {
        extraOpts = "--profiling=false";
        rootCaFile = pki.ca.bundle;
        serviceAccountKeyFile = pki.certs."sa".key;
        kubeconfig = {
          certFile = pki.certs."controller-manager-cert".cert;
          keyFile = pki.certs."controller-manager-cert".key;
        };
      };

      scheduler = {
        extraOpts = "--profiling=false";
        kubeconfig = {
          certFile = pki.certs."scheduler-cert".cert;
          keyFile = pki.certs."scheduler-cert".key;
        };
      };
    };

    # The apiserver runs as `kubernetes` and cannot create its audit log's
    # directory under /var/log.
    systemd.services.kube-apiserver.serviceConfig = {
      LogsDirectory = "kubernetes";
      LogsDirectoryMode = "0700";
    };

    networking.firewall.allowedTCPPorts = [
      cfg.apiserverPort
      10257
      10259
    ];

    boot.kernelModules = [ "wireguard" ];
  };
}
