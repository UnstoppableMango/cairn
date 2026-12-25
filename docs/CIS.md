# CIS Kubernetes Benchmark

The single-node VM test runs [kube-bench](https://github.com/aquasecurity/kube-bench) on the node and fails on any failed check.
`examples/single-node/tests/vm/kube-bench.nix` holds the wrapper, `cairn-cis`, and the list of checks it skips.
The benchmark is CIS 1.12, the newest that kube-bench 0.16 ships.
It targets Kubernetes 1.32 to 1.34.

kube-bench reads a kubeadm host by default.
The wrapper points it at the paths NixOS uses and reads etcd's settings from its environment.
Section 5 (workload policies) is all manual review and does not run.

## Skipped checks

Each skipped check fails on cairn for a reason that holds on every cairn cluster.

| Checks | Reason |
| --- | --- |
| 1.1.1 to 1.1.8 | The control plane runs as systemd units, so no static pod manifest exists. |
| 1.1.15 to 1.1.18, 4.1.1, 4.1.5, 4.1.6, 4.1.9 | Unit files, kubeconfigs and the kubelet's config are world-readable store paths. They name key files and hold no secret. |
| 1.1.13, 1.1.14 | The admin kubeconfig is `/etc/kubernetes/admin.kubeconfig`, mode 0640, readable by `cluster.cairn.adminGroup` (`wheel`). Set the group to `null` for 0600. |
| 1.1.19 | Keys are clan vars under `/run/secrets`, mode 0400, each owned by the user its daemon runs as. The benchmark expects root, since kubeadm runs every daemon as root. |
| 1.2.30 | See the open decisions. |

## Open decisions

These defaults stay as they are, because a change can break a running cluster on upgrade.
The first one is a scored check.
The rest are manual checks, which kube-bench reports as warnings.

| Check | Change | Risk on a running cluster | Recommendation |
| --- | --- | --- | --- |
| 1.2.30 | `--service-account-extend-token-expiration=false` | A pod whose client never re-reads its token loses access after one hour, down from one year. | Turn it off after `serviceaccount_stale_tokens_total` on the apiserver stays at zero. |
| 1.2.1 | `--anonymous-auth=false` | HAProxy and keepalived probe `/readyz` with no credentials, so every backend goes down. | Keep anonymous access for `/livez`, `/readyz` and `/healthz` only, through an `AuthenticationConfiguration` file. |
| 1.2.27, 1.2.28 | Encrypt Secrets in etcd | Every apiserver needs the same key before any of them writes with it. | Add it, with the key as a shared clan var and `identity` as the fallback provider. |
| 4.2.14 | `seccompDefault: true` | A pod that relies on an unconfined seccomp profile and does not ask for one gets `RuntimeDefault`. | Add an option, off by default, and turn it on per cluster. |
| 4.2.13 | `podPidsLimit` | The limit counts threads, and Ceph OSDs start thousands. | Add an option with no default. |
| 1.2.29, 4.2.12 | Restrict TLS cipher suites | A client limited to CBC suites can no longer connect. Go's defaults are already close to the list. | Set them. |
| 1.2.3 | `DenyServiceExternalIPs` | A Service can no longer gain an `externalIPs` entry. Existing entries stay. | Turn it on. |
| 2.7 | A CA for etcd alone | Every etcd and apiserver certificate changes issuer, which needs a rollout that trusts both CAs. | Leave it. The etcd client certificate is the one credential the shared CA exposes etcd to, and only the apiserver, the etcd members and `cluster.cairn.adminGroup` can read its key. |
| 1.2.11 | `AlwaysPullImages` | Images seeded into containerd stop working, and those run CoreDNS and the other addons. | Leave it off. |
| 1.2.9 | `EventRateLimit` | It needs limits tuned to each cluster. | Leave it off. |
