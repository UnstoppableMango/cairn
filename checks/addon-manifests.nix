# Evaluation-only coverage for the hand-authored addon manifests.
#
# The manifests reach a live cluster through inoculant, which renders them to
# JSON on the machine. Forcing that rendering here would mean IFD over clan
# vars paths that only exist after `clan vars generate`, so this calls the
# manifest sets directly with fixtures instead: enough to catch a typo, a
# missing RBAC rule, or a manifest that cannot be serialized, which is what
# the VM test cannot reach and the option-tree check does not force.
{ pkgs, lib }:
let
  seededImage = import ../modules/service/seeded-image.nix;

  metricsServer = import ../modules/service/metrics-server/manifests.nix {
    image = {
      imageName = "metrics-server";
      imageTag = "0.7.2";
    };
    nodeNames = [
      "cp1"
      "cp2"
    ];
    replicas = 2;
    kubeletCaFile = "/etc/cairn/ca.crt";
    metricResolution = "15s";
    extraArgs = [ "--v=2" ];
  };

  kubeStateMetrics = import ../modules/service/kube-state-metrics/manifests.nix {
    image = {
      imageName = "kube-state-metrics";
      imageTag = "2.20.0";
    };
    nodeNames = [ "cp1" ];
    replicas = 2;
    extraArgs = [ "--v=2" ];
  };

  ksmContainer = lib.head kubeStateMetrics.kube-state-metrics-deployment.spec.template.spec.containers;

  container = lib.head metricsServer.metrics-server-deployment.spec.template.spec.containers;

  hasArg = prefix: lib.any (a: lib.hasPrefix prefix a) container.args;

  expectations = [
    {
      msg = "metrics-server registers the Metrics API with the aggregation layer";
      cond =
        metricsServer.metrics-server-apiservice.metadata.name == "v1beta1.metrics.k8s.io"
        && metricsServer.metrics-server-apiservice.spec.service.name == "metrics-server";
    }
    {
      # Without the auth-delegator binding every request the apiserver proxies
      # is rejected, and without the auth-reader RoleBinding metrics-server
      # cannot authenticate the front proxy at all.
      msg = "metrics-server can delegate authn/authz to the apiserver";
      cond =
        metricsServer.metrics-server-auth-delegator.roleRef.name == "system:auth-delegator"
        &&
          metricsServer.metrics-server-auth-reader.roleRef.name
          == "extension-apiserver-authentication-reader";
    }
    {
      msg = "kubectl top works for non-admins via the aggregated view roles";
      cond =
        metricsServer.metrics-server-aggregated-reader.metadata.labels
          ? "rbac.authorization.k8s.io/aggregate-to-view";
    }
    {
      msg = "metrics-server may read the kubelet metrics endpoints it scrapes";
      cond = lib.any (
        r: r.resources == [ "nodes/metrics" ] && r.verbs == [ "get" ]
      ) metricsServer.metrics-server-cr.rules;
    }
    {
      # The kubelet serving cert's only SAN is the machine's advertise
      # address, so dropping either flag turns every scrape into a TLS
      # verification failure.
      msg = "kubelet scrapes verify against the cluster CA by address";
      cond =
        hasArg "--kubelet-certificate-authority=" && hasArg "--kubelet-preferred-address-types=InternalIP";
    }
    {
      msg = "the container's arguments and mounts agree on the CA path";
      cond = lib.any (m: m.mountPath == "/etc/cairn/ca.crt") container.volumeMounts;
    }
    {
      msg = "the image is the seeded one, never pulled";
      cond = container.image == "metrics-server:0.7.2" && container.imagePullPolicy == "Never";
    }
    {
      # #103: during a partial control-plane rollout only some nodes have
      # the new tag, so the pod must require the label advertising it.
      msg = "pods only schedule onto nodes that advertise the seeded image tag";
      cond =
        let
          affinity = metricsServer.metrics-server-deployment.spec.template.spec.affinity;
          terms = affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms;
        in
        lib.length terms == 1
        && lib.elem {
          key = seededImage.label "metrics-server";
          operator = "In";
          values = [ "0.7.2" ];
        } (lib.head terms).matchExpressions;
    }
    {
      msg = "settings the option tree threads through reach the manifests";
      cond =
        let
          affinity = metricsServer.metrics-server-deployment.spec.template.spec.affinity;
          terms = affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms;
          hostnames = (lib.head (lib.head terms).matchExpressions).values;
        in
        metricsServer.metrics-server-deployment.spec.replicas == 2
        && lib.elem "--v=2" container.args
        &&
          hostnames == [
            "cp1"
            "cp2"
          ];
    }
    {
      msg = "kube-state-metrics runs the seeded image, never pulled";
      cond = ksmContainer.image == "kube-state-metrics:2.20.0" && ksmContainer.imagePullPolicy == "Never";
    }
    {
      msg = "kube-state-metrics pods only schedule onto nodes that advertise the seeded image tag";
      cond =
        let
          affinity = kubeStateMetrics.kube-state-metrics-deployment.spec.template.spec.affinity;
          terms = affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms;
        in
        lib.elem {
          key = seededImage.label "kube-state-metrics";
          operator = "In";
          values = [ "2.20.0" ];
        } (lib.head terms).matchExpressions;
    }
    {
      # An exporter only reads the API; a write verb here would be an
      # escalation path for anyone who can exec into the pod.
      msg = "the kube-state-metrics ClusterRole grants list/watch and nothing else";
      cond =
        let
          rules = kubeStateMetrics.kube-state-metrics-cr.rules;
        in
        rules != [ ]
        && lib.all (
          r:
          r.verbs == [
            "list"
            "watch"
          ]
        ) rules
        && lib.any (r: lib.elem "pods" r.resources) rules;
    }
    {
      msg = "the kube-state-metrics Service exposes the metrics port";
      cond = lib.any (
        p: p.port == 8080 && p.targetPort == "http-metrics"
      ) kubeStateMetrics.kube-state-metrics-svc.spec.ports;
    }
    {
      msg = "kube-state-metrics settings the option tree threads through reach the manifests";
      cond =
        kubeStateMetrics.kube-state-metrics-deployment.spec.replicas == 2
        && lib.elem "--v=2" ksmContainer.args;
    }
  ];

  failures = map (e: e.msg) (lib.filter (e: !e.cond) expectations);
in
lib.throwIf (failures != [ ])
  "checks/addon-manifests.nix: the addon manifests no longer hold: ${lib.concatStringsSep "; " failures}"
  (
    pkgs.runCommand "cairn-addon-manifests" { } ''
      # Forces every manifest through the JSON serialization inoculant
      # renders them with on the machine.
      echo ${builtins.hashString "sha256" (builtins.toJSON metricsServer)} > /dev/null
      echo ${builtins.hashString "sha256" (builtins.toJSON kubeStateMetrics)} > /dev/null
      touch "$out"
    ''
  )
