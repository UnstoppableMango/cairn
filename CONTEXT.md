# Cairn

Kubernetes clusters on NixOS machines managed by clan, where one storage cluster serves every other cluster.

## Language

### Clusters

**Storage cluster**:
The bare-metal cluster that runs only Ceph and serves storage to every other cluster.
_Avoid_: Ceph cluster, main cluster

**Workload cluster**:
A cluster that runs applications and consumes the storage cluster's storage.
_Avoid_: Tenant cluster, consumer cluster

**Persistent cluster**:
A cluster declared in Nix and deployed by clan, which exists until someone removes it from that declaration.

**Ephemeral cluster**:
A short-lived virtual cluster running inside another cluster, created at runtime for a test or CI job.
_Avoid_: Test cluster, temporary cluster

### Machines

**Host**:
A physical clan machine.
_Avoid_: Hypervisor, server, box

**VM node**:
A Kubernetes node that is a NixOS virtual machine on a host, and a clan machine in its own right.
_Avoid_: Guest, microVM
