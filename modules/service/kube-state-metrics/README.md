# kube-state-metrics

Optional [kube-state-metrics](https://github.com/kubernetes/kube-state-metrics)
bootstrap via inoculant, exposing the state of the cluster's objects as
Prometheus metrics (`kube_pod_info`, `kube_deployment_status_replicas`, and
the rest). cairn ships no scraper; point your own at the Service.

Manifests (ServiceAccount, ClusterRole, ClusterRoleBinding, Deployment and
Service) are hand-authored in `./manifests.nix`, the same way
[metrics-server](../metrics-server) handles its own. The ClusterRole is
upstream's standard one without the `tokenreviews` and `subjectaccessreviews`
rules, which only `--auth-filter` needs, so it grants `list` and `watch` only.

The container image is built from kubepkgs' `kube-state-metrics` for the
cluster's pinned Kubernetes minor and seeded onto the assigned machines that
run a kubelet. nixpkgs' build is not tied to a Kubernetes minor, so a cluster
that pins no minor takes kubepkgs' newest.

As with [coredns](../coredns), each seeding machine labels its node
`cairn/kube-state-metrics-image=<tag>` through inoculant, and the Deployment
requires that label along with `kubernetes.io/hostname` in `nodeNames`.

## Exports and consumes

None. It reads the apiserver through its ServiceAccount.

## Options

The `control-plane` role takes `kubernetesVersion`. NixOS-side,
`cluster.cairn.kubeStateMetrics` holds:

| Option | Default | Notes |
|---|---|---|
| `nodeNames` | the role's machines | Nodes the pods may schedule onto |
| `replicas` | `1` | Each replica serves every series |
| `extraArgs` | `[ ]` | Appended to the container's arguments |
| `package` | the pinned minor's `sigs.kube-state-metrics` | |
| `image` | built from `package` | Seeded, never pulled |

The Service `kube-system/kube-state-metrics` serves metrics on 8080
(`http-metrics`) and its own telemetry on 8081 (`telemetry`).

Requires [inoculant](../inoculant) and [kubeconfig](../kubeconfig) assigned to
the same machine.
