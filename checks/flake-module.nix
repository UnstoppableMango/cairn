# Coverage for `flakeModules.default`'s `cairn.clusters` interface: the option
# tree in flakeModules/cluster/options.nix and the lowering in
# flakeModules/cluster/lower.nix.
#
# Nothing else in CI touches them. The single-node VM test writes its
# inventory by hand (that's the point of it), and examples/ha-cluster is a
# separate flake `nix flake check` never descends into, so without this the
# whole interface could break unnoticed.
#
# Evaluation-only, like ./consumer-services.nix and for the same reasons: the
# lowering's output is an inventory, and the thing worth proving is that clan
# accepts it and that the settings land where they should. Booting five
# machines would prove nothing further about this file's subject.
{
  # Cairn's `clan.modules` registry, i.e. what a consumer flake sees as
  # `inputs.cairn.clan.modules`.
  cairnModules,
  clan-core,
  nixpkgs,
  kubepkgs,
  # pkgs/upgrade, run against the example's plan with `--dry-run`.
  cairn-upgrade,
  pkgs,
  lib,
}:
let
  inherit (pkgs.stdenv.hostPlatform) system;

  # The exact release the example pins, so the assertions below can name the
  # derivations a pinned machine must end up with rather than describe them.
  pinned = kubepkgs.legacyPackages.${system}.kubernetes."1.36";

  cairnLib = import ../lib { inherit lib; };

  # Run the example's spec through the option tree exactly as flake-parts
  # would, so defaults and types apply, then lower it. Going through
  # `evalModules` directly rather than `flake-parts.lib.mkFlake` keeps this to
  # the two files under test.
  exampleSpec = import ../examples/ha-cluster/cluster.nix {
    inherit system;
    moduleInput = "cairn";
  };

  evalSpec =
    spec:
    (lib.evalModules {
      modules = [
        { options.cairn = import ../flakeModules/cluster/options.nix { inherit lib; }; }
        { cairn.clusters.example = spec; }
      ];
    }).config.cairn.clusters.example;

  lowerSpec =
    spec:
    import ../flakeModules/cluster/lower.nix { inherit lib cairnLib; } {
      name = "example";
      multi = false;
    } (evalSpec spec);

  # What `cairn-upgrade` walks, as the `cairn-upgrade-plan` output emits it.
  plan = import ../flakeModules/cluster/plan.nix { inherit lib; } {
    cluster = evalSpec exampleSpec;
  };
  planFile = pkgs.writeText "cairn-upgrade-plan.json" (builtins.toJSON { example = plan; });

  lowered = lowerSpec exampleSpec;

  # The example sets no cluster-wide reservation, so on its own it cannot tell
  # a machine falling back to the cluster value from one falling back to `{}`.
  withClusterReservation = lowerSpec (
    lib.recursiveUpdate exampleSpec {
      services.kubelet.systemReserved = {
        cpu = "500m";
        memory = "1Gi";
      };
    }
  );

  withNodeExporter = lowerSpec (
    lib.recursiveUpdate exampleSpec {
      services.node-exporter = {
        openFirewall = true;
        port = 9200;
      };
    }
  );

  # Same stand-in for a downstream consumer flake as ./consumer-services.nix:
  # clan reads `config.self.inputs` to resolve `module.input = "cairn"`.
  mkConsumer =
    lowered:
    clan-core.lib.clan {
      self.inputs = {
        cairn.clan.modules = cairnModules;
        inherit nixpkgs;
      };

      directory = ./.;

      imports = [ lowered ];

      inventory.meta.name = "cairn-flake-module";
    };

  consumer = mkConsumer lowered;

  firewallPortsOf =
    c: machine: c.config.nixosConfigurations.${machine}.config.networking.firewall.allowedTCPPorts;

  inherit (lowered.inventory) instances;

  settingsOf =
    instance: role: machine:
    instances.${instance}.roles.${role}.machines.${machine}.settings;

  # Facts about the lowering that a typo would silently change. Written as
  # assertions rather than probes because each is a specific claim about what
  # ./cluster/lower.nix produced.
  expectations = [
    {
      msg = "every service in the example lowers to an instance";
      cond =
        lib.attrNames instances == [
          "apiserver"
          "coredns"
          "etcd"
          "flux"
          "inoculant"
          "kube-state-metrics"
          "kubeconfig"
          "kubelet"
          "loadbalancer"
          "metrics-server"
          "network"
          "pki"
        ];
    }
    {
      msg = "a lone cluster's instances are unprefixed";
      cond = instances ? pki;
    }
    {
      msg = "control-plane machines get etcd, workers don't";
      cond =
        lib.attrNames instances.etcd.roles.member.machines == [
          "cp1"
          "cp2"
          "cp3"
        ];
    }
    {
      msg = "each etcd member advertises its own IP";
      cond = (settingsOf "etcd" "member" "cp2").ip == "10.10.0.12";
    }
    {
      msg = "the loadbalancer moves the apiservers off the VIP-facing port";
      cond = (settingsOf "apiserver" "control-plane" "cp1").apiserverPort == 6444;
    }
    {
      msg = "cluster-wide settings reach the apiserver role";
      cond =
        let
          s = settingsOf "apiserver" "control-plane" "cp1";
        in
        s.vip == "10.10.0.10" && s.clusterName == "example";
    }
    {
      msg = "every machine runs a kubelet, under one role";
      cond =
        lib.attrNames instances.kubelet.roles.node.machines == [
          "cp1"
          "cp2"
          "cp3"
          "worker1"
          "worker2"
        ];
    }
    {
      msg = "every kubelet carries the cluster-wide settings";
      cond =
        (settingsOf "kubelet" "node" "worker1").vip == "10.10.0.10"
        && (settingsOf "kubelet" "node" "cp1").vip == "10.10.0.10";
    }
    {
      # Workers take pods; control-plane machines are nodes without being
      # scheduling targets, unless `machines.<name>.schedulable` says so.
      msg = "schedulability follows the machine's role";
      cond =
        (settingsOf "kubelet" "node" "worker1").schedulable
        && !(settingsOf "kubelet" "node" "cp1").schedulable;
    }
    {
      # A machine's own cap wins; everything else takes the cluster value,
      # which is kubelet's 110 until the cluster says otherwise.
      msg = "a per-machine maxPods overrides the cluster default";
      cond =
        (settingsOf "kubelet" "node" "worker1").maxPods == 250
        && (settingsOf "kubelet" "node" "worker2").maxPods == 110
        && (settingsOf "kubelet" "node" "cp1").maxPods == 110;
    }
    {
      # The role setting has to reach the KubeletConfiguration file, not stop
      # at the inventory.
      msg = "maxPods reaches the rendered kubelet configuration";
      cond =
        consumer.config.nixosConfigurations.worker1.config.services.kubernetes.kubelet.extraConfig.maxPods
        == 250;
    }
    {
      # Same precedence as maxPods: the machine's own figure wins, everything
      # else takes the cluster's, which is empty until the cluster says
      # otherwise.
      msg = "a per-machine reservation overrides the cluster default";
      cond =
        (settingsOf "kubelet" "node" "worker1").systemReserved == {
          cpu = "2";
          memory = "4Gi";
        }
        && (settingsOf "kubelet" "node" "worker2").systemReserved == { };
    }
    {
      msg = "a machine without its own reservation takes the cluster's";
      cond =
        let
          reservedOf =
            m:
            withClusterReservation.inventory.instances.kubelet.roles.node.machines.${m}.settings.systemReserved;
        in
        reservedOf "worker1" == {
          cpu = "2";
          memory = "4Gi";
        }
        &&
          reservedOf "worker2" == {
            cpu = "500m";
            memory = "1Gi";
          };
    }
    {
      msg = "reservations reach the rendered kubelet configuration";
      cond =
        let
          cfg = consumer.config.nixosConfigurations.worker1.config.services.kubernetes.kubelet.extraConfig;
        in
        cfg.systemReserved == {
          cpu = "2";
          memory = "4Gi";
        }
        && cfg.evictionHard == { "memory.available" = "1Gi"; };
    }
    {
      # An unset reservation is left out of the KubeletConfiguration rather
      # than written as `{}`, so a consumer setting one directly on
      # services.kubernetes.kubelet.extraConfig does not collide.
      msg = "an unset reservation is absent from the rendered configuration";
      cond =
        let
          cfg = consumer.config.nixosConfigurations.worker2.config.services.kubernetes.kubelet.extraConfig;
        in
        !(cfg ? systemReserved) && !(cfg ? kubeReserved) && !(cfg ? evictionHard);
    }
    {
      # Containers inherit containerd's soft limit, so this is the limit every
      # pod starts with, schedulable node or not.
      msg = "containerd raises the nofile limit containers inherit";
      cond =
        let
          limitOf =
            m:
            consumer.config.nixosConfigurations.${m}.config.systemd.services.containerd.serviceConfig.LimitNOFILE
              or null;
        in
        limitOf "worker1" == 1048576 && limitOf "cp1" == 1048576;
    }
    {
      msg = "node-exporter's port stays closed unless asked for";
      cond = !(lib.elem 9100 (firewallPortsOf consumer "worker1"));
    }
    {
      # Every kubelet machine runs the DaemonSet, control plane included.
      msg = "node-exporter.openFirewall opens its port on every kubelet machine";
      cond =
        let
          c = mkConsumer withNodeExporter;
        in
        lib.all (m: lib.elem 9200 (firewallPortsOf c m)) [
          "cp1"
          "worker1"
        ];
    }
    {
      # Added beside nixpkgs' default runc handler rather than replacing it,
      # on every kubelet, schedulable node or not.
      msg = "extra containerd runtime handlers reach every kubelet";
      cond =
        let
          runtimesOf =
            m:
            consumer.config.nixosConfigurations.${m}.config.virtualisation.containerd.settings.plugins."io.containerd.grpc.v1.cri".containerd.runtimes
              or { };
          ok =
            m:
            (runtimesOf m).runc-cgroup-writable.cgroup_writable or false
            && (runtimesOf m).runc.runtime_type or null == "io.containerd.runc.v2";
        in
        ok "worker1" && ok "cp1";
    }
    {
      # Per machine: worker2 opts in and worker1 keeps containerd's default.
      msg = "nix-snapshotter reaches only the machines that enable it";
      cond =
        let
          nodeOf = m: consumer.config.nixosConfigurations.${m}.config;
          snapshotterOf =
            m:
            (nodeOf m)
            .virtualisation.containerd.settings.plugins."io.containerd.grpc.v1.cri".containerd.snapshotter
              or null;
          imageService =
            m: lib.hasInfix "--image-service-endpoint" (nodeOf m).services.kubernetes.kubelet.extraOpts;
        in
        snapshotterOf "worker2" == "nix"
        &&
          (nodeOf "worker2").virtualisation.containerd.settings.proxy_plugins.nix.capabilities == [
            "remap-ids"
          ]
        && imageService "worker2"
        && (nodeOf "worker2").systemd.services.nix-snapshotter.enable
        && snapshotterOf "worker1" != "nix"
        && !(imageService "worker1");
    }
    {
      msg = "per-machine keepalived priorities survive the lowering";
      cond =
        (settingsOf "loadbalancer" "control-plane" "cp1").keepalivedPriority == 150
        && (settingsOf "loadbalancer" "control-plane" "cp3").keepalivedPriority == 50;
    }
    {
      msg = "the pinned Kubernetes minor reaches every kubelet";
      cond =
        (settingsOf "kubelet" "node" "worker1").kubernetesVersion == "1.36"
        && (settingsOf "kubelet" "node" "cp1").kubernetesVersion == "1.36";
    }
    {
      # The kubepkgs-built symlinkJoin lands as the machine's combined
      # Kubernetes package. Evaluation-only: the derivation is never built.
      msg = "the version pin produces the kubepkgs package set";
      cond = lib.hasInfix "1.36" consumer.config.nixosConfigurations.cp1.config.services.kubernetes.package.name;
    }
    {
      msg = "the pinned Kubernetes minor reaches every etcd member";
      cond = (settingsOf "etcd" "member" "cp1").kubernetesVersion == "1.36";
    }
    {
      # The member's etcd is the pinned minor's, named outright: a weaker
      # claim (an etcd that is not nixpkgs') also holds for every other minor
      # kubepkgs ships. Evaluation-only; the derivations are never built.
      msg = "the version pin reaches the etcd server and its tools";
      cond =
        let
          etcd = consumer.config.nixosConfigurations.cp1.config;
        in
        etcd.services.etcd.package == pinned.deps.etcd
        &&
          etcd.cluster.cairn.etcd.tools == [
            pinned.deps.etcdctl
            pinned.deps.etcdutl
          ];
    }
    {
      msg = "the pinned Kubernetes minor reaches every kubeconfig machine";
      cond = (settingsOf "kubeconfig" "node" "cp1").kubernetesVersion == "1.36";
    }
    {
      # The kubectl on an operator's PATH is the pinned minor's, not nixpkgs',
      # which can drift past the one-minor kubectl skew.
      msg = "the version pin reaches the kubectl on the machine's PATH";
      cond =
        consumer.config.nixosConfigurations.cp1.config.cluster.cairn.kubeconfig.kubectl == pinned.kubectl;
    }
    {
      msg = "metrics-server bootstraps from the control-plane machines";
      cond = instances."metrics-server".roles.control-plane.machines ? cp1;
    }
    {
      # The addon's image is built from the pinned minor's metrics-server,
      # named outright: nixpkgs ships none, so a weaker claim about the
      # package's name holds for every minor kubepkgs has.
      msg = "the pinned minor supplies the metrics-server image";
      cond =
        let
          ms = consumer.config.nixosConfigurations.cp1.config.cluster.cairn.metricsServer;
        in
        ms.package == pinned.sigs.metrics-server
        &&
          ms.nodeNames == [
            "cp1"
            "cp2"
            "cp3"
          ];
    }
    {
      msg = "kube-state-metrics bootstraps from every control-plane machine";
      cond =
        lib.attrNames instances."kube-state-metrics".roles.control-plane.machines == [
          "cp1"
          "cp2"
          "cp3"
        ];
    }
    {
      msg = "the pinned minor supplies the kube-state-metrics image";
      cond =
        let
          ksm = consumer.config.nixosConfigurations.cp1.config.cluster.cairn.kubeStateMetrics;
        in
        ksm.package == pinned.sigs.kube-state-metrics
        && ksm.image.imageTag == pinned.sigs.kube-state-metrics.version;
    }
    {
      # kubeadm ties CoreDNS to the minor, so cluster DNS moves with the pin
      # instead of following nixpkgs.
      msg = "the pinned minor supplies the CoreDNS image";
      cond =
        consumer.config.nixosConfigurations.cp1.config.cluster.cairn.coredns.package == pinned.deps.coredns;
    }
    {
      msg = "apiserver health checking reaches the loadbalancer and defaults on";
      cond = (settingsOf "loadbalancer" "control-plane" "cp1").healthCheck.enable;
    }
    {
      msg = "HAProxy probes backend readiness rather than TCP reachability";
      cond = lib.hasInfix "httpchk GET /readyz" consumer.config.nixosConfigurations.cp1.config.services.haproxy.config;
    }
    {
      msg = "a change to the HAProxy config reloads haproxy";
      cond =
        let
          node = consumer.config.nixosConfigurations.cp1.config;
        in
        lib.elem node.environment.etc."haproxy.cfg".source node.systemd.services.haproxy.reloadTriggers;
    }
    {
      msg = "keepalived tracks local apiserver readiness for the VIP election";
      cond =
        consumer.config.nixosConfigurations.cp1.config.services.keepalived.vrrpInstances.VI_K8S.trackScripts
        == [ "check_apiserver" ];
    }
    {
      # keepalived silently drops a track script whose user does not exist.
      msg = "the keepalived track script runs as an account that exists";
      cond =
        let
          cp1 = consumer.config.nixosConfigurations.cp1.config;
          inherit (cp1.services.keepalived.vrrpScripts.check_apiserver) user group;
        in
        cp1.users.users ? ${user} && cp1.users.groups ? ${group};
    }
    {
      msg = "cluster machines are excluded from bulk updates by default";
      cond =
        consumer.config.nixosConfigurations.cp1.config.clan.core.deployment.requireExplicitUpdate
        && consumer.config.nixosConfigurations.worker1.config.clan.core.deployment.requireExplicitUpdate;
    }
    {
      msg = "node labels carry each machine's role";
      cond =
        (settingsOf "inoculant" "node" "cp1").nodeLabels ? "node-role.kubernetes.io/control-plane"
        && (settingsOf "inoculant" "node" "worker1").nodeLabels ? "node-role.kubernetes.io/worker";
    }
    {
      # worker1 sets nodeLabels in examples/ha-cluster; the role label has to
      # survive alongside it rather than being replaced by it.
      msg = "machine node labels merge with the role label";
      cond =
        (settingsOf "inoculant" "node" "worker1").nodeLabels == {
          "node-role.kubernetes.io/worker" = "";
          "example.com/gpu" = "true";
        };
    }
    {
      # The merge above passes either way round, since the two keys differ.
      # Overriding the role key is what pins the order: the machine wins.
      msg = "a machine node label can override the role label";
      cond =
        let
          overridden = lowerSpec (
            exampleSpec
            // {
              machines = exampleSpec.machines // {
                worker2 = exampleSpec.machines.worker2 // {
                  nodeLabels."node-role.kubernetes.io/worker" = "override";
                };
              };
            }
          );
        in
        overridden.inventory.instances.inoculant.roles.node.machines.worker2.settings.nodeLabels == {
          "node-role.kubernetes.io/worker" = "override";
        };
    }
    {
      msg = "flux settings reach the control plane";
      cond = (settingsOf "flux" "control-plane" "cp1").branch == "main";
    }
    {
      msg = "machines are tagged by role";
      cond = lowered.inventory.machines.worker1.tags == [ "worker" ];
    }
    {
      # The other half of the surface: options no inventory setting reaches,
      # emitted as NixOS config onto the machines whose roles declare them.
      # The mirror image — a value landing on a machine that has no such
      # option — needs no assertion here, since the probe below evaluates
      # both machines and would fail outright.
      msg = "NixOS-level options reach the machines that declare them";
      cond =
        let
          cp1 = consumer.config.nixosConfigurations.cp1.config.cluster.cairn;
        in
        cp1.apiServerPort == 6443 && cp1.coredns.replicas == 2 && cp1.etcd.initialClusterState == "new";
    }
    {
      # Workers before the control plane would put a kubelet ahead of its
      # apiserver mid-rollout; the VIP holder (cp1) goes last so the VIP
      # moves once.
      msg = "the upgrade plan walks the control plane by ascending VIP priority, then workers";
      cond =
        map (m: m.machine) plan.machines == [
          "cp3"
          "cp2"
          "cp1"
          "worker1"
          "worker2"
        ];
    }
    {
      msg = "the upgrade plan drains workers but not master-only machines, and gates on the pinned minor";
      cond =
        let
          byName = lib.listToAttrs (map (m: lib.nameValuePair m.machine m) plan.machines);
        in
        !byName.cp1.drain
        && byName.cp1.etcd
        && byName.worker1.drain
        && !byName.worker1.etcd
        && byName.worker1.kubernetesVersion == "1.36"
        && byName.worker1.targetHost == "root@10.10.0.21"
        && plan.apiserverPort == 6444;
    }
    {
      # NixOS defaults this to false, which rejects every CSI node plugin and
      # Ceph OSD daemon at admission. Assert the whole path, since the value
      # only matters where it lands on services.kubernetes.
      msg = "apiserver machines allow privileged pods by default";
      cond = consumer.config.nixosConfigurations.cp1.config.services.kubernetes.apiserver.allowPrivileged;
    }
  ];

  failures = map (e: e.msg) (lib.filter (e: !e.cond) expectations);

  # Force clan's own view of the generated inventory: a control-plane and a
  # worker machine, so both kubelet roles and the whole dependency chain
  # (pki → etcd/apiserver exports → loadbalancer backends) actually resolve.
  #
  # String context is discarded so this stays an evaluation check, and
  # nothing pki-derived is probed: those resolve to clan vars paths that only
  # exist after `clan vars generate`.
  probe =
    map
      (
        machine:
        let
          node = consumer.config.nixosConfigurations.${machine}.config;
        in
        {
          inherit (node.services.kubernetes) roles;
          haproxy = builtins.unsafeDiscardStringContext "${toString node.services.haproxy.config}";
          etcd = node.services.etcd.initialCluster;
          apiServerURL = node.cluster.cairn.apiServerURL;
        }
      )
      [
        "cp1"
        "worker1"
      ];
in
lib.throwIf (failures != [ ])
  "checks/flake-module.nix: the lowering no longer holds: ${lib.concatStringsSep "; " failures}"
  (
    pkgs.runCommand "cairn-flake-module" { } ''
      ${builtins.deepSeq probe ":"}
      ${lib.getExe cairn-upgrade} --plan ${planFile} --dry-run > dry-run
      cat dry-run
      grep -q '^cp3 (control-plane; etcd,apiserver,kubelet)$' dry-run
      grep -q 'cordon and drain worker1' dry-run
      if grep -q 'cordon and drain cp' dry-run; then
        echo "dry run drains a master-only machine" >&2
        exit 1
      fi
      touch "$out"
    ''
  )
