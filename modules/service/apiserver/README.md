# apiserver

Runs kube-apiserver, kube-controller-manager, and kube-scheduler
(`services.kubernetes.roles = [ "master" ]`) on control-plane nodes.

Consumes the [etcd](../etcd) service's exported client URLs (via clan's
`endpoints` export interface) to build
`services.kubernetes.apiserver.etcd.servers`. Exports each node's
`ip:apiserverPort` the same way, consumed by the
[loadbalancer](../loadbalancer) service to build its HAProxy backend list.

Needs [pki](../pki) assigned to the same machines for certificates, and
[kubelet](../kubelet)'s `node` role for the kubelet running alongside the
apiserver. It does not need an etcd member on its own machine:
it dials etcd over the network, and the client cert it authenticates with is
declared in `../etcd-client.nix`, shared with the [etcd](../etcd) role.

`allowPrivileged` defaults to `true`, overriding the NixOS default of
`false`. CSI node plugins and Ceph OSD daemons hardcode
`securityContext.privileged`, and the apiserver rejects them at admission
without it. Set it to `false` on clusters that run no such workload.

The apiserver writes an audit log to `/var/log/kubernetes/audit.log`, at the
`Metadata` level: every write, and every request that touches a Secret,
ConfigMap or token. Reads of anything else and lease renewals are left out.
It keeps ten rotated files of 100 MB for 30 days, so about 1.1 GB at most.
Profiling endpoints are off on the apiserver, controller manager and
scheduler.
