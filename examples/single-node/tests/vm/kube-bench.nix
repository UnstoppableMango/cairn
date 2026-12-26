# `cairn-cis` on node1: kube-bench's CIS Kubernetes Benchmark run, failing on
# any FAIL outside `skip`. Manual checks report WARN and pass.
{
  nodes.node1 =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      benchmark = "cis-1.12";

      # Checks cairn fails, under the reason each is left failing.
      skip = [
        # The control plane runs as systemd units, so no static pod manifest
        # exists.
        "1.1.1"
        "1.1.2"
        "1.1.3"
        "1.1.4"
        "1.1.5"
        "1.1.6"
        "1.1.7"
        "1.1.8"
        # Unit files, kubeconfigs and the kubelet's config are world-readable
        # store paths. They name key files and hold no secret.
        "1.1.15"
        "1.1.16"
        "1.1.17"
        "1.1.18"
        "4.1.1"
        "4.1.5"
        "4.1.6"
        "4.1.9"
        # `cluster.cairn.adminGroup` may read the admin kubeconfig.
        "1.1.13"
        "1.1.14"
        # Keys are clan vars under /run/secrets, each owned by the user its
        # daemon runs as.
        "1.1.19"
        # A client that never refreshes its token loses access after an hour
        # once tokens stop being extended.
        "1.2.30"
      ];

      # nixpkgs keeps the kubelet's config in a `let`, so the unit's command
      # line is the only place its path can be read from.
      kubeletConf = lib.head (
        builtins.match ".*--config=([^[:space:]]+).*" config.systemd.services.kubelet.serviceConfig.ExecStart
      );

      paths = pkgs.writeText "kube-bench-config.yaml" (
        builtins.toJSON {
          master.etcd.datadirs = [ config.services.etcd.dataDir ];
          node.kubelet = {
            confs = [ kubeletConf ];
            cafile = [ config.cluster.cairn.pki.ca.cert ];
          };
        }
      );

      # kube-bench ships its checks for a kubeadm host. NixOS has no /bin/ps,
      # which the binary and the checks both call by that path.
      kube-bench = pkgs.kube-bench.overrideAttrs (old: {
        postPatch = (old.postPatch or "") + ''
          substituteInPlace cmd/util.go --replace-fail '"/bin/ps"' '"ps"'
        '';
      });

      # nixpkgs configures etcd through its environment, which the etcd checks
      # read only when a check names a command printing it.
      cfg = pkgs.runCommand "kube-bench-cfg" { nativeBuildInputs = [ pkgs.yq-go ]; } ''
        cp -r ${kube-bench}/share/kube-bench/cfg $out
        chmod -R u+w $out
        cd $out/${benchmark}
        sed -i -E 's,/bin/(ps|cat|grep),\1,g' *.yaml
        yq -i '.groups[].checks[].audit_env = "tr \"\\0\" \"\\n\" < /proc/$(pgrep -xn etcd)/environ"' etcd.yaml
        cp ${paths} config.yaml
      '';
    in
    {
      environment.systemPackages = [
        (pkgs.writeShellApplication {
          name = "cairn-cis";
          runtimeInputs = [
            kube-bench
          ]
          ++ (with pkgs; [
            coreutils
            findutils
            gawk
            gnugrep
            gnused
            procps
          ]);
          text = ''
            exec kube-bench run --config-dir ${cfg} --benchmark ${benchmark} \
              --targets master,etcd,controlplane,node \
              --skip ${lib.concatStringsSep "," skip} --exit-code 1 "$@"
          '';
        })
      ];
    };
}
