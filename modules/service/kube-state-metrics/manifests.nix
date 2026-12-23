{
  image,
  nodeNames,
  replicas,
  extraArgs,
}:
let
  ports = import ./ports.nix;

  seededImage = import ../seeded-image.nix;

  labels = {
    "app.kubernetes.io/name" = "kube-state-metrics";
  };

  listWatch = apiGroup: resources: {
    apiGroups = [ apiGroup ];
    inherit resources;
    verbs = [
      "list"
      "watch"
    ];
  };

  subject = {
    kind = "ServiceAccount";
    name = "kube-state-metrics";
    namespace = "kube-system";
  };
in
{
  kube-state-metrics-sa = {
    apiVersion = "v1";
    kind = "ServiceAccount";
    metadata = {
      name = "kube-state-metrics";
      namespace = "kube-system";
      inherit labels;
    };
  };

  # Upstream's examples/standard role, less the tokenreviews and
  # subjectaccessreviews `create` rules that only `--auth-filter` uses.
  kube-state-metrics-cr = {
    apiVersion = "rbac.authorization.k8s.io/v1";
    kind = "ClusterRole";
    metadata = {
      name = "kube-state-metrics";
      inherit labels;
    };
    rules = [
      (listWatch "" [
        "configmaps"
        "secrets"
        "nodes"
        "pods"
        "services"
        "serviceaccounts"
        "resourcequotas"
        "replicationcontrollers"
        "limitranges"
        "persistentvolumeclaims"
        "persistentvolumes"
        "namespaces"
        "endpoints"
      ])
      (listWatch "apps" [
        "statefulsets"
        "daemonsets"
        "deployments"
        "replicasets"
      ])
      (listWatch "batch" [
        "cronjobs"
        "jobs"
      ])
      (listWatch "autoscaling" [ "horizontalpodautoscalers" ])
      (listWatch "policy" [ "poddisruptionbudgets" ])
      (listWatch "certificates.k8s.io" [ "certificatesigningrequests" ])
      (listWatch "discovery.k8s.io" [ "endpointslices" ])
      (listWatch "storage.k8s.io" [
        "storageclasses"
        "volumeattachments"
      ])
      (listWatch "admissionregistration.k8s.io" [
        "mutatingadmissionpolicies"
        "mutatingadmissionpolicybindings"
        "mutatingwebhookconfigurations"
        "validatingadmissionpolicies"
        "validatingadmissionpolicybindings"
        "validatingwebhookconfigurations"
      ])
      (listWatch "networking.k8s.io" [
        "networkpolicies"
        "ingressclasses"
        "ingresses"
      ])
      (listWatch "coordination.k8s.io" [ "leases" ])
      (listWatch "rbac.authorization.k8s.io" [
        "clusterrolebindings"
        "clusterroles"
        "rolebindings"
        "roles"
      ])
    ];
  };

  kube-state-metrics-crb = {
    apiVersion = "rbac.authorization.k8s.io/v1";
    kind = "ClusterRoleBinding";
    metadata = {
      name = "kube-state-metrics";
      inherit labels;
    };
    roleRef = {
      apiGroup = "rbac.authorization.k8s.io";
      kind = "ClusterRole";
      name = "kube-state-metrics";
    };
    subjects = [ subject ];
  };

  kube-state-metrics-deployment = {
    apiVersion = "apps/v1";
    kind = "Deployment";
    metadata = {
      name = "kube-state-metrics";
      namespace = "kube-system";
      inherit labels;
    };
    spec = {
      inherit replicas;
      selector.matchLabels = labels;
      template = {
        metadata.labels = labels;
        spec = {
          serviceAccountName = "kube-state-metrics";
          # Same node pinning as coredns: the image is seeded onto these
          # machines only.
          affinity = seededImage.affinity "kube-state-metrics" image nodeNames;
          tolerations = [
            {
              key = "node-role.kubernetes.io/master";
              operator = "Exists";
              effect = "NoSchedule";
            }
            {
              key = "unschedulable";
              operator = "Exists";
              effect = "NoSchedule";
            }
            {
              key = "CriticalAddonsOnly";
              operator = "Exists";
            }
          ];
          containers = [
            {
              name = "kube-state-metrics";
              image = "${image.imageName}:${image.imageTag}";
              imagePullPolicy = "Never";
              args = [
                "--port=${toString ports.metrics}"
                "--telemetry-port=${toString ports.telemetry}"
              ]
              ++ extraArgs;
              ports = [
                {
                  name = "http-metrics";
                  containerPort = ports.metrics;
                  protocol = "TCP";
                }
                {
                  name = "telemetry";
                  containerPort = ports.telemetry;
                  protocol = "TCP";
                }
              ];
              livenessProbe = {
                httpGet = {
                  path = "/livez";
                  port = "http-metrics";
                };
                initialDelaySeconds = 5;
                timeoutSeconds = 5;
              };
              readinessProbe = {
                httpGet = {
                  path = "/readyz";
                  port = "telemetry";
                };
                initialDelaySeconds = 5;
                timeoutSeconds = 5;
              };
              securityContext = {
                allowPrivilegeEscalation = false;
                readOnlyRootFilesystem = true;
                runAsNonRoot = true;
                runAsUser = 65534;
                capabilities.drop = [ "ALL" ];
                seccompProfile.type = "RuntimeDefault";
              };
            }
          ];
        };
      };
    };
  };

  kube-state-metrics-svc = {
    apiVersion = "v1";
    kind = "Service";
    metadata = {
      name = "kube-state-metrics";
      namespace = "kube-system";
      inherit labels;
    };
    spec = {
      selector = labels;
      ports = [
        {
          name = "http-metrics";
          port = ports.metrics;
          targetPort = "http-metrics";
          protocol = "TCP";
        }
        {
          name = "telemetry";
          port = ports.telemetry;
          targetPort = "telemetry";
          protocol = "TCP";
        }
      ];
    };
  };
}
