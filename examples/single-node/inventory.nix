{
  moduleInput ? "cairn",
  ip ? "10.10.0.11",
  vip ? ip,
  apiserverPort ? 6443,
  clusterName ? "single-node",
}:
{
  inventory.machines.node1 = {
    tags = [ "control-plane" ];
  };

  inventory.instances = {
    pki = {
      module.name = "@UnstoppableMango/pki";
      module.input = moduleInput;

      roles.node.tags.all = { };
    };

    etcd = {
      module.name = "@UnstoppableMango/etcd";
      module.input = moduleInput;

      roles.member.machines.node1.settings = { inherit ip clusterName; };
    };

    apiserver = {
      module.name = "@UnstoppableMango/apiserver";
      module.input = moduleInput;

      roles.control-plane.machines.node1.settings = {
        inherit
          ip
          vip
          clusterName
          apiserverPort
          ;
      };
    };

    kubelet = {
      module.name = "@UnstoppableMango/kubelet";
      module.input = moduleInput;

      roles.node.machines.node1.settings = { inherit ip vip clusterName; };
    };

    network = {
      module.name = "@UnstoppableMango/network";
      module.input = moduleInput;

      # `tags` is membership-only; clan never reads settings nested under a
      # tag (only role-wide `roles.<role>.settings` and per-machine
      # `roles.<role>.machines.<name>.settings` feed evalMachineSettings), so
      # the role-wide settings applying to every tag-matched machine go here.
      roles.node.tags = [ "all" ];
      roles.node.settings = { inherit vip clusterName; };
    };

    kubeconfig = {
      module.name = "@UnstoppableMango/kubeconfig";
      module.input = moduleInput;

      roles.node.tags = [ "all" ];
      roles.node.settings = { inherit vip clusterName; };
    };

    inoculant = {
      module.name = "@UnstoppableMango/inoculant";
      module.input = moduleInput;

      roles.node.tags.control-plane = { };
      roles.node.settings.nodeLabels = {
        "node-role.kubernetes.io/control-plane" = "";
      };
    };

    coredns = {
      module.name = "@UnstoppableMango/coredns";
      module.input = moduleInput;

      roles.control-plane.tags.control-plane = { };
    };

    metrics-server = {
      module.name = "@UnstoppableMango/metrics-server";
      module.input = moduleInput;

      roles.control-plane.tags.control-plane = { };
    };

    kube-state-metrics = {
      module.name = "@UnstoppableMango/kube-state-metrics";
      module.input = moduleInput;

      roles.control-plane.tags.control-plane = { };
    };
  };
}
