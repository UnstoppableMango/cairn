{
  cairnModules,
}:
let
  vip = "192.168.1.100";
in
{
  name = "single-node-cluster";

  imports = [ ./kube-bench.nix ];

  clan = {
    directory = ./.;

    test.useContainers = false;

    modules = cairnModules;

    imports = [
      (import ../../inventory.nix {
        moduleInput = "self";
        # The test VM's own address on vlan 1, which the NixOS test
        # framework assigns as 192.168.<vlan>.<nodeNumber>. Not 127.0.0.1:
        # the apiserver refuses to advertise an address in the loopback
        # range when the endpoint reconciler maintains the kubernetes
        # service endpoints, which is the default.
        ip = "192.168.1.1";
        # The example skips the loadbalancer, but the test adds one so the
        # keepalived track script runs somewhere. HAProxy takes 6443 on the
        # VIP, so the apiserver moves to 6444, as in a real HA topology.
        inherit vip;
        apiserverPort = 6444;
      })
      {
        inventory.instances.loadbalancer = {
          module.name = "@UnstoppableMango/loadbalancer";
          module.input = "self";

          roles.control-plane.machines.node1.settings = {
            inherit vip;
            interface = "eth1";
          };
        };
      }
    ];

    machines.node1 =
      { pkgs, ... }:
      let
        # Throwaway root and intermediate, generated at eval time so the pki
        # service's interactive CA prompt (clan vars generate) never fires in
        # the test. The intermediate is the cluster CA and the root is its
        # chain, the shape of a cluster CA issued by an organisation root.
        # Set here (clan.machines.node1) rather than on the nixosTest's
        # `nodes.node1` because vars/generators are computed from
        # clanInternals.machines (fed by clan.machines), a separate
        # evaluation from the nixosTest node config.
        testCa =
          pkgs.runCommand "single-node-test-ca"
            {
              nativeBuildInputs = [ pkgs.cfssl ];
            }
            ''
              mkdir -p "$out"
              echo '{"CN":"single-node-cluster test root","key":{"algo":"ecdsa","size":256}}' > root.json
              cfssl gencert -initca root.json | cfssljson -bare root
              echo '{"CN":"single-node-cluster test CA","key":{"algo":"ecdsa","size":256}}' > ca.json
              cfssl genkey -initca ca.json | cfssljson -bare ca
              echo '{"signing":{"default":{"expiry":"87600h","usages":["cert sign","crl sign"],"ca_constraint":{"is_ca":true,"max_path_len":0,"max_path_len_zero":true}}}}' > config.json
              cfssl sign -ca root.pem -ca-key root-key.pem -config config.json ca.csr | cfssljson -bare ca
              mv root.pem "$out/root"
              mv ca.pem "$out/crt"
              mv ca-key.pem "$out/key"
            '';
      in
      {
        services.kubernetes.roles = [ "node" ];

        cluster.cairn.pki.ca = {
          override = {
            crt = "${testCa}/crt";
            key = "${testCa}/key";
          };
          chain = [ (builtins.readFile "${testCa}/root") ];
        };
      };
  };

  nodes.node1 =
    { pkgs, ... }:
    let
      # busybox linked into /bin so the test script can exec tools inside the
      # container by a path that does not depend on a store path, which the
      # test script cannot interpolate from here anyway.
      smokeTestImage = pkgs.dockerTools.buildImage {
        name = "smoke-test";
        tag = "test";
        copyToRoot = pkgs.buildEnv {
          name = "smoke-test-root";
          paths = [ pkgs.busybox ];
          pathsToLink = [ "/bin" ];
        };
        config.Cmd = [
          "/bin/sleep"
          "3600"
        ];
      };
    in
    {
      services.kubernetes.kubelet.seedDockerImages = [ smokeTestImage ];

      environment.systemPackages = [ pkgs.openssl ];

      # A wheel member, the default `cluster.cairn.adminGroup`, for checking
      # that etcdctl and kubectl work for someone other than root.
      users.users.admin = {
        isNormalUser = true;
        extraGroups = [ "wheel" ];
      };

      # The seeded images (coredns, metrics-server, kube-state-metrics, the
      # pause shim and this test's own) land in containerd's store on the
      # VM's writable disk. The NixOS test default is small enough that
      # kubelet's image garbage collector crosses its disk-usage threshold
      # and deletes the seeded images, which then cannot be re-pulled: every
      # pod fails with ErrImageNeverPull long after the import succeeded.
      virtualisation.diskSize = 8192;
      virtualisation.memorySize = 4096;
    };

  testScript = ''
    start_all()

    node1.wait_for_unit("etcd.service")
    node1.wait_for_unit("kube-apiserver.service")
    node1.wait_for_unit("kubelet.service")
    node1.wait_for_unit("flannel.service")

    node1.wait_until_succeeds("kubectl get --raw=/healthz")
    node1.wait_until_succeeds("kubectl get nodes | grep -q ' Ready'")

    # etcdctl and kubectl need no flags or environment: sudo resets the
    # environment, and the admin user reaches the keys through its group.
    # `--endpoints` has to work alongside the defaults, since etcdctl refuses
    # a flag that duplicates an ETCDCTL_* variable.
    node1.succeed("sudo -u admin etcdctl endpoint health")
    node1.succeed("sudo -u admin etcdctl --endpoints=https://192.168.1.1:2379 member list")
    node1.succeed("sudo -u admin kubectl get nodes")
    node1.succeed("env -i HOME=/root /run/current-system/sw/bin/etcdctl endpoint health")
    node1.succeed("env -i HOME=/root /run/current-system/sw/bin/kubectl get nodes")

    # The bundle pods trust verifies the apiserver under OpenSSL, which,
    # unlike Go, rejects a trust bundle that stops at an intermediate.
    node1.wait_until_succeeds(
        "kubectl get configmap kube-root-ca.crt -o jsonpath='{.data.ca\\.crt}'"
        " > /tmp/kube-root-ca.crt"
    )
    node1.succeed(
        "openssl s_client -connect 192.168.1.1:6443 -CAfile /tmp/kube-root-ca.crt"
        " -verify_return_error </dev/null"
    )

    # No trailing command override: the image's own Cmd already runs sleep by
    # absolute path. Overriding it with a bare "sleep" here would fail to
    # exec, since the container has no $PATH to resolve it against, which is
    # also why the exec below spells out /bin/nslookup.
    #
    # wait_until_succeeds, not succeed: node Ready doesn't imply the
    # controller-manager has finished creating the default namespace's
    # default ServiceAccount yet, so the first attempt can race it and fail
    # with "serviceaccount default not found". A failed `kubectl run` creates
    # no pod, so retrying is safe.
    node1.wait_until_succeeds(
        "kubectl run smoke-test --image=smoke-test:test --image-pull-policy=Never"
        " --restart=Never"
    )
    node1.wait_until_succeeds(
        "kubectl get pod smoke-test -o jsonpath='{.status.phase}' | grep -q Running"
    )

    node1.wait_until_succeeds(
        "kubectl -n kube-system get deployment coredns"
        " -o jsonpath='{.status.readyReplicas}' | grep -q '^[1-9]'"
    )

    # Cluster DNS end to end, not just a ready Deployment: the pod's
    # resolver, the kube-dns ClusterIP, kube-proxy's rule for it, and
    # CoreDNS' answer for an in-cluster Service all have to line up.
    node1.wait_until_succeeds(
        "kubectl exec smoke-test -- /bin/nslookup"
        " kubernetes.default.svc.cluster.local"
    )

    # metrics-server: the Deployment lands on the node whose image was
    # seeded, the aggregation layer routes the Metrics API to it, and a
    # scrape of the local kubelet succeeds over TLS verified against the
    # cluster CA. `kubectl top` is the only one of the three that proves the
    # scrape itself worked.
    node1.wait_until_succeeds(
        "kubectl -n kube-system get deployment metrics-server"
        " -o jsonpath='{.status.readyReplicas}' | grep -q '^[1-9]'"
    )
    node1.wait_until_succeeds(
        "kubectl get apiservice v1beta1.metrics.k8s.io"
        " -o jsonpath='{.status.conditions[?(@.type==\"Available\")].status}'"
        " | grep -q True"
    )
    node1.wait_until_succeeds("kubectl top node node1 | grep -q node1")

    # kube-state-metrics: scraped through its Service from inside the
    # cluster, it reports the pod this test runs, which proves its RBAC lets
    # it list pods and not just that the Deployment came up. Not `grep -q`:
    # it exits at the first match, and under pipefail the SIGPIPE that
    # kubectl then gets on the rest of the output fails the pipeline.
    node1.wait_until_succeeds(
        "kubectl exec smoke-test -- /bin/wget -qO-"
        " http://kube-state-metrics.kube-system.svc.cluster.local:8080/metrics"
        " | grep '^kube_pod_info{.*pod=\"smoke-test\"' >/dev/null"
    )

    node1.wait_until_succeeds(
        "kubectl get node node1 -o jsonpath='{.metadata.labels}'"
        " | grep -q 'node-role.kubernetes.io/control-plane'"
    )

    # The CIS benchmark, less the checks kube-bench.nix lists as skipped.
    # Failures last: nix shows only the end of a failed build's log.
    node1.succeed(
        "cairn-cis --noremediations > /tmp/cis.txt"
        " || { cat /tmp/cis.txt; grep -F '[FAIL]' /tmp/cis.txt; false; } >&2"
    )

    # Last, since it stops the apiserver. keepalived drops a track script
    # whose user does not exist and carries on without it, so a running
    # unit proves nothing on its own.
    node1.wait_for_unit("keepalived.service")
    node1.wait_until_succeeds("ip -4 addr show eth1 | grep -q 'inet ${vip}/'")
    node1.fail(
        "journalctl -u keepalived.service"
        " | grep -E 'does not exist|track script check_apiserver not found'"
    )

    def keepalived_since(since, pattern):
        node1.wait_until_succeeds(
            f"journalctl -u keepalived.service --since @{since} | grep -E '{pattern}'"
        )

    stopped = node1.succeed("date +%s").strip()
    node1.succeed("systemctl stop kube-apiserver.service")
    keepalived_since(stopped, r"VRRP_Script\(check_apiserver\) failed")
    keepalived_since(stopped, "Changing effective priority from [0-9]+ to [0-9]+")

    started = node1.succeed("date +%s").strip()
    node1.succeed("systemctl start kube-apiserver.service")
    keepalived_since(started, r"VRRP_Script\(check_apiserver\) succeeded")
    node1.wait_until_succeeds("kubectl get --raw=/readyz")
    node1.wait_until_succeeds("kubectl get nodes | grep -q ' Ready'")
  '';
}
