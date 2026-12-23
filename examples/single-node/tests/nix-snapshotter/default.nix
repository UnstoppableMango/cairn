{
  cairnModules,
  globset,
}:
# Whether pods can run straight off the node's nix store, through
# nix-snapshotter, and build through the node's nix-daemon, on the same
# one-node cluster the single-node-cluster test boots. It settles the open
# questions before any real node adopts this: a user-namespaced pod
# (hostUsers: false) on a nix-snapshotter image, since nix-snapshotter does
# not advertise containerd's id-remapping capability; a sandboxed build from
# that pod through the node daemon; and registry images, here the seeded
# addon images, still running with nix-snapshotter as the snapshotter.
let
  base = import ../vm/default.nix { inherit cairnModules; };
in
base
// {
  name = "nix-snapshotter";

  nodes.node1 =
    { lib, pkgs, ... }:
    let
      # nixpkgs' `nix-snapshotter.buildImage` passthru calls upstream's
      # package.nix without the `globset` argument it requires, so it fails
      # to evaluate. Call that package.nix here with it.
      nix-snapshotter = pkgs.callPackage "${pkgs.nix-snapshotter.src}/package.nix" {
        inherit globset;
      };

      # Resolved by nix: the image is a store path whose layers name store
      # paths, which nix-snapshotter bind-mounts from the node's store rather
      # than unpacking.
      image = nix-snapshotter.buildImage {
        name = "store-probe";
        resolvedByNix = true;
        copyToRoot = [
          (pkgs.buildEnv {
            name = "store-probe-root";
            paths = [
              pkgs.busybox
              pkgs.nix
            ];
            pathsToLink = [ "/bin" ];
          })
          # Every volume's mount point, present in the image, so the pods do
          # not depend on runc creating them among bind-mounted store paths.
          (pkgs.runCommand "store-probe-mountpoints" { } ''
            mkdir -p $out/tmp $out/nix/var/nix/daemon-socket \
              $out/var/run/secrets/kubernetes.io/serviceaccount
          '')
        ];
        config = {
          entrypoint = [
            "/bin/sleep"
            "3600"
          ];
          env = [ "PATH=/bin" ];
        };
      };

      pod =
        name: spec:
        pkgs.writeText "${name}.json" (
          builtins.toJSON {
            apiVersion = "v1";
            kind = "Pod";
            metadata = { inherit name; };
            spec = {
              restartPolicy = "Never";
              containers = [
                (
                  {
                    name = "probe";
                    image = "nix:0${image}";
                    imagePullPolicy = "IfNotPresent";
                  }
                  // (spec.container or { })
                )
              ];
            }
            // removeAttrs spec [ "container" ];
          }
        );

      # The node's whole store, read-only, so a path the daemon builds is
      # visible to the pod, and the daemon's socket. The emptyDir /tmp is
      # HOME, for nix's cache.
      nodeStore = {
        volumes = [
          {
            name = "tmp";
            emptyDir = { };
          }
          {
            name = "nix-store";
            hostPath = {
              path = "/nix/store";
              type = "Directory";
            };
          }
          {
            name = "nix-daemon";
            hostPath = {
              path = "/nix/var/nix/daemon-socket";
              type = "Directory";
            };
          }
        ];
        container = {
          env = [
            {
              name = "NIX_REMOTE";
              value = "daemon";
            }
            {
              name = "HOME";
              value = "/tmp";
            }
          ];
          volumeMounts = [
            {
              name = "tmp";
              mountPath = "/tmp";
            }
            {
              name = "nix-store";
              mountPath = "/nix/store";
              readOnly = true;
            }
            {
              name = "nix-daemon";
              mountPath = "/nix/var/nix/daemon-socket";
            }
          ];
        };
      };

      # Fails outside a sandbox: a sandboxed builder sees no /var/lib.
      probeDrv = pkgs.writeText "sandbox-probe.nix" ''
        derivation {
          name = "sandbox-probe";
          system = "${pkgs.stdenv.hostPlatform.system}";
          builder = "/bin/sh";
          args = [ "-c" "if [ -e /var/lib ]; then exit 1; fi; echo sandboxed > $out" ];
        }
      '';
    in
    {
      imports = [ base.nodes.node1 ];

      # The kubelet service's own switch: nix-snapshotter as containerd's
      # snapshotter and the kubelet's image service.
      cluster.cairn.kubelet.nixSnapshotter.enable = true;

      environment.etc = {
        "nix-snapshotter-test/plain.json".source = pod "plain" { };
        "nix-snapshotter-test/userns.json".source = pod "userns" (nodeStore // { hostUsers = false; });
        # The seeded registry-style image, unpacked by the embedded overlay
        # snapshotter, with a volume whose mount point runc has to create
        # inside a directory of the image's layer.
        "nix-snapshotter-test/userns-registry.json".source = pod "userns-registry" {
          hostUsers = false;
          volumes = [
            {
              name = "probe";
              emptyDir = { };
            }
          ];
          container = {
            image = "smoke-test:test";
            imagePullPolicy = "Never";
            volumeMounts = [
              {
                name = "probe";
                mountPath = "/nix/probe";
              }
            ];
          };
        };
        "nix-snapshotter-test/sandbox-probe.nix".source = probeDrv;
      };

      # The derivation's builder is the sandbox's /bin/sh, so the build needs
      # nothing fetched: the VM has no network to fetch from.
      virtualisation.additionalPaths = [ pkgs.busybox-sandbox-shell ];

      # A user-namespaced pod gets its volumes idmapped, and the default VM
      # store is the host's, shared over virtiofs, which refuses
      # MOUNT_ATTR_IDMAP. A disk image puts the store on ext4, as on a real
      # node.
      virtualisation.useBootLoader = true;
      # The disk image's filesystem is built just big enough for the store
      # closure, with nothing to spare for containerd's images or etcd. A
      # larger virtual disk, and the partition and ext4 grown into it at boot,
      # give them room. The image is sparse.
      virtualisation.diskSize = lib.mkForce 20480;
      boot.growPartition = true;
      # Not `fileSystems`: the VM module replaces that with its own
      # virtualisation.fileSystems through mkVMOverride.
      virtualisation.fileSystems."/".autoResize = true;
    };

  testScript = ''
    # Each wait gets 300s rather than the 900s default, and a failure prints
    # what the cluster was doing, so a broken run explains itself near the end
    # of the log instead of in a grep of the kubelet journal.
    TIMEOUT = 300
    UNITS = ["etcd", "kube-apiserver", "kubelet", "containerd", "nix-snapshotter"]


    def diagnose(pod=None):
        for unit in UNITS:
            print(f"--- journal: {unit}")
            print(node1.execute(f"journalctl --no-pager -n 25 -u {unit}")[1])
        print("--- pods")
        print(node1.execute("kubectl get pods -A -o wide")[1])
        if pod:
            print(f"--- pod {pod}")
            print(node1.execute(f"kubectl describe pod {pod}")[1])


    def step(action, pod=None):
        try:
            return action()
        except Exception:
            diagnose(pod)
            raise


    def wait(command, pod=None):
        return step(lambda: node1.wait_until_succeeds(command, timeout=TIMEOUT), pod)


    start_all()

    step(lambda: node1.wait_for_unit("nix-snapshotter.service", timeout=TIMEOUT))
    step(lambda: node1.wait_for_unit("kubelet.service", timeout=TIMEOUT))
    wait("kubectl get nodes | grep -q ' Ready'")

    # Registry-style images still run: the seeded coredns image goes through
    # nix-snapshotter's embedded overlay snapshotter.
    wait(
        "kubectl -n kube-system get deployment coredns"
        " -o jsonpath='{.status.readyReplicas}' | grep -q '^[1-9]'"
    )

    # A nix:0 image, resolved from the node's store. Retrying the apply covers
    # the same default-ServiceAccount race the other test has.
    wait("kubectl apply -f /etc/nix-snapshotter-test/plain.json")
    wait("kubectl get pod plain -o jsonpath='{.status.phase}' | grep -q Running", "plain")

    # The same image in a user-namespaced pod, with the node store and the
    # daemon socket mounted.
    wait("kubectl apply -f /etc/nix-snapshotter-test/userns.json")
    wait("kubectl get pod userns -o jsonpath='{.status.phase}' | grep -q Running", "userns")
    uid_map = node1.succeed("kubectl exec userns -- cat /proc/self/uid_map")
    assert not uid_map.split()[:2] == ["0", "0"], f"not user-namespaced: {uid_map}"

    # A build from inside that pod, through the node's daemon, in its sandbox.
    # The expression is a store path, so the pod sees it through the store
    # mount; the /etc entry is only a symlink to it.
    probe = node1.succeed("readlink -f /etc/nix-snapshotter-test/sandbox-probe.nix").strip()
    # The driver does not log a failed command's output, so print nix's.
    status, output = node1.execute(
        f"kubectl exec userns -- nix-build --no-out-link {probe} 2>&1"
    )
    print(output)
    if status != 0:
        diagnose("userns")
        print("--- journal: nix-daemon")
        print(node1.execute("journalctl --no-pager -n 40 -u nix-daemon")[1])
        raise Exception(f"nix-build in the userns pod failed (exit {status})")
    out = output.strip().splitlines()[-1]
    assert out.startswith("/nix/store/"), out
    assert node1.succeed(f"cat {out}").strip() == "sandboxed"
    assert node1.succeed(f"kubectl exec userns -- cat {out}").strip() == "sandboxed"

    # A registry image in a user-namespaced pod: its layers have to read as
    # owned by the pod's root, or runc cannot create /nix/probe and the pod
    # cannot write to /nix.
    wait("kubectl apply -f /etc/nix-snapshotter-test/userns-registry.json")
    wait(
        "kubectl get pod userns-registry -o jsonpath='{.status.phase}' | grep -q Running",
        "userns-registry",
    )
    uid_map = node1.succeed("kubectl exec userns-registry -- cat /proc/self/uid_map")
    assert not uid_map.split()[:2] == ["0", "0"], f"not user-namespaced: {uid_map}"
    node1.succeed("kubectl exec userns-registry -- /bin/touch /nix/probe/ok /nix/ok")
  '';
}
