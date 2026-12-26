# Conformance

Cairn runs the upstream Kubernetes conformance suite, the specs labelled `[Conformance]` in `e2e.test`, in three ways.

| Run | Cluster | Specs | Trigger |
| --- | --- | --- | --- |
| `legacyPackages.conformance-network` | one-node VM | `sig-network` conformance specs | the `Conformance` workflow, on every PR |
| `legacyPackages.conformance` | one-node VM | every conformance spec | the `Conformance` workflow, weekly and on demand |
| sonobuoy | a deployed cluster | every conformance spec | by hand |

Neither VM run is a flake check.
`nix flake check` boots every VM test at once, and a fourth VM beside the others made them time out on a CI runner.

## The VM runs

Both VM runs are the NixOS test in `examples/single-node/tests/conformance`.
It boots the cluster the `single-node-cluster` test boots, pinned to kubepkgs' latest Kubernetes minor.
It builds `e2e.test` from the source of that kubepkgs release, so the specs match the cluster's version.

```sh
nix build .#legacyPackages.x86_64-linux.conformance --option allow-import-from-derivation true --print-build-logs
```

The build needs KVM.
On a four-core machine the parallel pass takes about 30 minutes and the serial pass about 20.
It succeeds only when every spec passes.
Its output holds `e2e.log` and the JUnit report of each pass.
Serial specs run in a second pass, after the parallel one.

The VM has no network, so a fixed-output derivation fetches the test images from `registry.k8s.io` and the kubelet imports them at start.
`e2e.test --list-images` names the tags, so they follow the Kubernetes version.
A Kubernetes bump in kubepkgs fetches the images again, and when a tag moved the build fails with a hash mismatch that prints the new `outputHash`.
A change to the image list alone does not fetch again: set `outputHash = lib.fakeHash`, build, and copy the hash the error prints.
The hash is of the amd64 images, so the runs exist on `x86_64-linux` only.
A spec that needs an image outside the fetched set fails with `ErrImageNeverPull` or `ImagePullBackOff`; add the image's name to the `grep` in the test and refresh the hash.

The VM runs skip four of the 462 specs, which this cluster cannot pass:

- `should have at least two untainted nodes` and `Daemon set should rollback without unnecessary restarts`, because the cluster has one node.
- `ImageVolume should succeed with pod and pull policy of Always` and `Projected PodCertificate should allow server and client pods to establish an mTLS connection`, because their pods pull with a policy of `Always`, which needs a registry.

To run other specs, change `conformance.labels`, a [Ginkgo label filter](https://onsi.github.io/ginkgo/#spec-labels).

## A certifying run

The VM cluster has one node, so the VM runs leave out the specs above, and the specs that need two schedulable nodes skip themselves.
A run that counts for [CNCF certification](https://github.com/cncf/k8s-conformance) needs a deployed cluster with at least two schedulable nodes and access to `registry.k8s.io`.
On a machine with the cluster's admin kubeconfig:

```sh
nix shell nixpkgs#sonobuoy
sonobuoy run --mode certified-conformance --wait
sonobuoy retrieve
sonobuoy delete --wait
```

The suite creates and deletes namespaces, and its disruptive specs taint nodes and restart pods.
Run it on a cluster that holds no workloads.
