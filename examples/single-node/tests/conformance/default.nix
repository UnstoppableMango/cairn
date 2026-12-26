# The upstream Kubernetes conformance suite against the one-node cluster the
# single-node-cluster test boots, pinned to kubepkgs' latest minor so the
# test binary and the cluster come from the same source. `conformance.labels`
# picks the specs. The specs that need two
# schedulable nodes skip themselves here, so this is not a certifying run;
# docs/CONFORMANCE.md covers that.
{
  cairnModules,
  kubepkgs,
}:
{
  config,
  lib,
  ...
}:
let
  cfg = config.conformance;
  pkgs = config.hostPkgs;
  release = kubepkgs.legacyPackages.${pkgs.stdenv.hostPlatform.system}.kubernetes.latest;

  # kubepkgs does not ship e2e.test, so build it and the ginkgo CLI it is
  # vendored with from the source its kubectl is built from.
  e2e = release.kubectl.overrideAttrs {
    pname = "kubernetes-e2e";
    buildPhase = ''
      runHook preBuild
      go test -c -ldflags "''${ldflags[*]}" -o $out/bin/e2e.test ./test/e2e
      go build -o $out/bin/ginkgo ./vendor/github.com/onsi/ginkgo/v2/ginkgo
      runHook postBuild
    '';
    dontInstall = true;
    doInstallCheck = false;
    meta = { };
  };

  # The test VM has no network, so the images the conformance specs run are
  # fetched here, at the tags this e2e.test names. The rest of
  # `--list-images` belongs to storage, performance and cloud specs outside
  # the conformance set. A new Kubernetes patch can move a tag, which changes
  # the hash.
  images =
    # A fixed-output path is found by name and hash alone, so the name
    # carries the version: a new one fetches again and shows a stale hash.
    pkgs.runCommand "conformance-images-${release.kubectl.version}"
      {
        nativeBuildInputs = [
          e2e
          pkgs.skopeo
        ];
        outputHashMode = "recursive";
        outputHash = "sha256-uVvVc+Y/FQSww9eJvjHiK4lV5Idohsrx1O3Pk/TWSk0=";
        impureEnvVars = lib.fetchers.proxyImpureEnvVars;
        SSL_CERT_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
      }
      ''
        mkdir $out
        for image in $(e2e.test --list-images | grep -E \
          '^registry\.k8s\.io/(e2e-test-images/)?(agnhost|busybox|etcd|glibc-dns-testing|nautilus|nginx|nonewprivs|pause|regression-issue-74839|sample-apiserver):'); do
          skopeo --insecure-policy --tmpdir "$TMPDIR" copy "docker://$image" \
            "docker-archive:$out/''${image//[\/:]/_}.tar:$image"
        done
      '';

  # Specs this VM cannot pass: the first two need a second node, and the
  # last two pull with a policy of Always, which needs a registry.
  skip = lib.concatStringsSep "|" [
    "at least two untainted nodes"
    "Daemon set.*rollback without unnecessary restarts"
    "ImageVolume.*pull policy of Always"
    "PodCertificate.*mTLS connection"
  ];

  # Serial specs cannot share the cluster with others, so they get a pass of
  # their own after the parallel one.
  run = procs: labels: ''
    node1.succeed(
        "mkdir -p /tmp/conformance && cd /tmp/conformance &&"
        " ginkgo --procs=${toString procs} --timeout=24h --no-color"
        " --label-filter='${labels}' --skip='${skip}'"
        " /run/current-system/sw/bin/e2e.test --"
        " --kubeconfig=/etc/kubernetes/admin.kubeconfig --provider=skeleton"
        " --disable-log-dump --report-dir=/tmp/conformance/procs-${toString procs}"
        " >> e2e.log 2>&1 || { cat e2e.log; false; }"
    )
  '';
in
{
  imports = [ (import ../vm/default.nix { inherit cairnModules; }) ];

  options.conformance.labels = lib.mkOption {
    type = lib.types.str;
    description = "Ginkgo label filter choosing the specs to run.";
  };

  config = {
    name = lib.mkForce "conformance";

    nodes.node1 =
      { pkgs, ... }:
      {
        cluster.cairn.kubernetesVersion = lib.mkForce (lib.versions.majorMinor release.kubectl.version);

        environment.systemPackages = [ e2e ];

        systemd.services.kubelet.preStart = lib.mkAfter ''
          for image in ${images}/*.tar; do
            ${pkgs.containerd}/bin/ctr -n k8s.io image import "$image"
          done
        '';

        virtualisation.cores = 4;
        virtualisation.diskSize = lib.mkForce 16384;
        virtualisation.memorySize = lib.mkForce 8192;
      };

    testScript = lib.mkForce ''
      start_all()

      node1.wait_for_unit("kubelet.service")
      node1.wait_until_succeeds("kubectl get nodes | grep -q ' Ready'")

      ${run config.nodes.node1.virtualisation.cores "(${cfg.labels}) && !Serial"}
      ${run 1 "(${cfg.labels}) && Serial"}

      # Ginkgo passes when a filter selects nothing.
      node1.succeed("grep -q '^Ran [1-9]' /tmp/conformance/e2e.log")

      # e2e.log and each pass's JUnit report become the build's output.
      node1.copy_from_machine("/tmp/conformance")
    '';
  };
}
