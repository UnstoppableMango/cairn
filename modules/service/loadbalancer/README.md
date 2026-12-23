# loadbalancer

Keepalived VRRP virtual IP plus an HAProxy TCP proxy fronting the apiserver
cluster: `VIP:6443` → round-robin to each apiserver node's internal port.

- **keepalived** — all assigned nodes run in `BACKUP` state; highest
  `keepalivedPriority` wins the VIP.
- **HAProxy** — binds the VIP on `:6443`, backends built from the
  [apiserver](../apiserver) service's exported `ip:port` list (clan's
  `endpoints` export interface). A deploy that changes the generated config,
  such as a new backend list, reloads haproxy rather than restarting it, so
  established apiserver connections survive.

## Health checking

With `healthCheck.enable` (the default), readiness drives both layers rather
than reachability:

- HAProxy probes each backend's `/readyz` over TLS (`option httpchk`) and
  takes an unready apiserver out of rotation after two failed probes 2s
  apart, each bounded at 2s. Until then, a connection that cannot reach its
  backend is retried and redispatched to another one, so a machine that
  drops off the network costs clients a retry rather than a failed request.
- keepalived runs a track script against the local apiserver's `/readyz` and
  subtracts `healthCheck.weight` (default 60) from the VRRP priority while it
  fails, so the VIP moves off a machine whose apiserver is down, not only one
  whose keepalived is down. Keep the weight larger than the priority gap
  between any two machines.

The track script only runs where an apiserver is assigned to the same
machine, since it asks whether *this* machine's apiserver is ready. A
loadbalancer machine that fronts apiservers it does not run gets HAProxy's
backend checks and a priority-only VIP election, which is the correct
behaviour: there is no local apiserver whose health should move the VIP.

The track script runs as `keepalived_script`, an unprivileged system user
and group the role creates alongside it. keepalived refuses to run a script
whose user does not exist and carries on without it, and the NixOS keepalived
module names that user by default without creating it.

`healthCheck.interval`, `.fall` and `.rise` tune the keepalived probe cadence.
Disabling the health check falls back to plain TCP checks and a
priority-only VIP election.
