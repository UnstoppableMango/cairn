{
  config,
  lib,
  ...
}:
let
  cfg = config.cluster.cairn.kubelet;
  pki = config.cluster.cairn.pki;
in
{
  options.cluster.cairn.kubelet = {
    advertiseAddress = lib.mkOption {
      type = lib.types.str;
      description = "IP address this node advertises for kubelet (included in the kubelet server certificate's SAN).";
    };

    schedulable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Whether pods may be scheduled onto this node.";
    };

    rootDir = lib.mkOption {
      type = lib.types.path;
      default = "/var/lib/kubelet";
      description = ''
        kubelet's `--root-dir`, where it keeps per-pod volume state and the
        CSI plugin and registration sockets.

        `/var/lib/kubelet` is the upstream default and the path CSI drivers
        hardcode as `hostPath` mounts (`plugins`, `plugins_registry`, `pods`),
        with a `Directory` type that fails rather than creating what's
        missing. nixpkgs instead points `--root-dir` at
        `services.kubernetes.dataDir`, which defaults to
        `/var/lib/kubernetes`, so a stock NixOS cluster cannot run a CSI
        driver until this is set back.

        Point it at `services.kubernetes.dataDir` on a cluster that already
        has live pod state under the nixpkgs path and cannot take the
        relocation.
      '';
    };

    maxPods = lib.mkOption {
      type = lib.types.ints.positive;
      default = 110;
      description = ''
        Pods the kubelet will admit, kubelet's own default being 110.

        The ceiling is the node's podCIDR: kube-controller-manager hands out
        a /24 per node by default, so 254 addresses, and a kubelet admitting
        more pods than that strands the excess without an IP. Raise
        `--node-cidr-mask-size` before going past it.
      '';
    };

    systemReserved = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      example = {
        cpu = "2";
        memory = "2Gi";
      };
      description = ''
        Resources withheld from pods for everything on the node that is not
        Kubernetes: the kernel, the container runtime, and whatever else the
        machine runs alongside its workloads.

        Node allocatable is capacity minus `systemReserved`, `kubeReserved`
        and the `evictionHard` memory threshold, and the scheduler places
        against allocatable rather than capacity. Reserving nothing lets the
        scheduler commit the whole machine and leaves host processes to
        contend with pods under the kernel OOM killer, which chooses by
        badness score rather than by what matters. Reserving too much strands
        capacity no pod can ever be given.

        Empty by default, which is kubelet's own behaviour.
      '';
    };

    kubeReserved = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      example = {
        cpu = "1";
        memory = "1Gi";
      };
      description = ''
        Resources withheld for the Kubernetes daemons themselves, the kubelet
        and the container runtime, as distinct from the rest of the host.

        Separate from `systemReserved` because the two are reported
        separately, so a node whose kubelet is being starved reads
        differently from one whose host services are.
      '';
    };

    evictionHard = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      example = {
        "memory.available" = "1Gi";
      };
      description = ''
        Thresholds at which the kubelet evicts pods with no grace period.

        The memory threshold also subtracts from allocatable, so it reserves
        as much as it triggers: it holds back a margin the scheduler cannot
        promise away, which is what gives eviction a chance to run before the
        kernel OOM killer does.

        Empty by default, which leaves kubelet's own thresholds in place
        rather than disabling eviction.
      '';
    };

    containerdRuntimes = lib.mkOption {
      type = lib.types.attrsOf (lib.types.attrsOf lib.types.anything);
      default = { };
      example = {
        runc-cgroup-writable = {
          runtime_type = "io.containerd.runc.v2";
          cgroup_writable = true;
          options.SystemdCgroup = true;
        };
      };
      description = ''
        containerd CRI runtime handlers added beside nixpkgs' default `runc`,
        each one a handler a Kubernetes RuntimeClass can name.

        Each value is written as-is under
        `plugins."io.containerd.grpc.v1.cri".containerd.runtimes.<name>`,
        the `version = 2` layout nixpkgs' kubernetes module writes. A handler
        inherits nothing from `runc`: set `runtime_type`, and
        `options.SystemdCgroup = true` to match the cgroup driver nixpkgs
        gives the kubelet.
      '';
    };
  };

  config = {
    cluster.cairn.pki.certs = {
      kubelet-cert = {
        cn = "system:node:${config.networking.hostName}";
        org = "system:nodes";
        hosts = [ cfg.advertiseAddress ];
        share = false;
        profile = "peer";
        owner = "root";
      };
      kubelet-client-cert = {
        cn = "system:node:${config.networking.hostName}";
        org = "system:nodes";
        share = false;
        profile = "client";
        owner = "root";
      };
    };

    services.kubernetes.kubelet = {
      # clan sets meta.domain, which causes networking.fqdnOrHostName to return
      # e.g. "node1.example.com". The NixOS kubelet default uses fqdnOrHostName,
      # but cert CNs are generated from the short hostname ("system:node:node1").
      # Node Authorizer rejects: cert subject "node1" cannot read node "node1.example.com".
      hostname = config.networking.hostName;
      # nixpkgs hardcodes --root-dir=${services.kubernetes.dataDir} with no
      # option of its own, and emits it ahead of extraOpts. A second --root-dir
      # wins, since pflag overwrites a scalar flag on repeat.
      extraOpts = "--root-dir=${cfg.rootDir}";
      # KubeletConfiguration rather than the deprecated --max-pods flag.
      # extraConfig is attrsOf json, so this merges per-key with whatever
      # else a consumer puts there.
      #
      # The reservation keys are omitted when empty rather than written as
      # `{}`. An empty attrset means the same thing to kubelet, but defining
      # the key here would collide with a consumer that still sets it
      # directly on services.kubernetes.kubelet.extraConfig.
      extraConfig = {
        maxPods = cfg.maxPods;
        # kubelet already refuses anonymous requests when it reads a config
        # file. Scanners read the file, so it says so. nixpkgs merges this
        # block over its `authentication` whole, so the rest is restated.
        authentication = {
          anonymous.enabled = false;
          x509.clientCAFile = pki.ca.cert;
          webhook = {
            enabled = true;
            cacheTTL = "10s";
          };
        };
      }
      // lib.optionalAttrs (cfg.systemReserved != { }) { inherit (cfg) systemReserved; }
      // lib.optionalAttrs (cfg.kubeReserved != { }) { inherit (cfg) kubeReserved; }
      // lib.optionalAttrs (cfg.evictionHard != { }) { inherit (cfg) evictionHard; };
      clientCaFile = pki.ca.cert;
      tlsCertFile = pki.certs."kubelet-cert".cert;
      tlsKeyFile = pki.certs."kubelet-cert".key;
      kubeconfig = {
        certFile = pki.certs."kubelet-client-cert".cert;
        keyFile = pki.certs."kubelet-client-cert".key;
      };
    };

    services.kubernetes.proxy.kubeconfig = {
      certFile = pki.certs."kube-proxy-cert".cert;
      keyFile = pki.certs."kube-proxy-cert".key;
    };

    networking.firewall.allowedTCPPorts = [
      10250
    ];
  };
}
