# Cluster Upgrades

This document is the design for upgrading a running cairn cluster: new Kubernetes minors, new nixpkgs pins, and the machinery that makes a rolling upgrade safe.
It records the architectural decisions first, then the phased implementation plan, then the manual runbook the tooling automates.

Status: phases 0 through 2 are implemented, apart from the etcd `initialClusterState` change in phase 0.
Phases 3 and 4 are design.

## Summary of Decisions

- **Clan remains the only deploy transport.**
  `clan machines update` already does the hard parts correctly: it builds on the target, registers the new generation in the bootloader (`switch-to-configuration boot`) before switching live, and wraps activation in `systemd-run` so it survives an SSH drop.
  Nothing here replaces or duplicates that pipeline.
- **A thin push orchestrator sequences updates.**
  Clan updates all selected machines in parallel with no ordering, health gates, hooks, or rollback command, and its eval-time exports cannot express runtime coordination.
  Rather than fight that model, a small flake app (`nix run .#upgrade`) invokes `clan machines update <machine>` one machine at a time and gates each step on etcd, apiserver, and node health.
  It deploys nothing itself.
- **Kubernetes versions come from [kubepkgs](https://github.com/unmango/kubepkgs), not from whichever nixpkgs happens to be locked.**
  kubepkgs exposes per-minor package sets (`kubernetes."1.33"` through `"1.36"` plus `latest`), which makes "hold the cluster at 1.34 while nixpkgs moves" and "step 1.34 to 1.35 to 1.36 one minor at a time" first-class operations.
- **Inoculant stays dumb.**
  It already carries in-cluster manifest migrations (CoreDNS, flux) by re-firing when its manifest hash changes during a normal switch.
  It gains no leases, waits, or ordering; it is per-node, one-shot, and has no view of the rollout.
- **Node-local coordination via activation scripts or pre-switch inhibitors is rejected.**
  The reasons are detailed below.
- **A CRD-driven clan operator is the end state.**
  A controller in the cluster reconciles a `ClusterUpgrade` resource by running the same gated sequence as the CLI, which turns a version bump merged to git into a hands-off fleet rollout via flux.
  The CLI ships first and de-risks the gating logic; the operator hosts that logic later.
- **Flake-ref-watching pull designs stay rejected.**
  An operator that watches a flake ref and builds in-cluster duplicates clan's transport and needs a nix store and evaluation inside the cluster.
  The operator above avoids both by reusing clan's push pipeline: builds happen on the target machine, and the rollout plan arrives as evaluated data.

## Why Not the Alternatives

### Runbook only

A manual upgrade of the five-node reference topology is roughly thirty ordered steps: five machines, each with an update, three health polls, and (for workers) cordon, drain, and uncordon.
That toil profile is exactly what produces skipped health checks.
The runbook still exists (see below) as the fallback when the orchestrator is unavailable, but it is the documentation of what the tool does, not the primary interface.

### Node-local self-coordination (kured-style)

The tempting pure-nix design is a NixOS pre-switch check on every node that acquires a cluster-wide coordination `Lease` using the node's admin kubeconfig, cordons and drains itself, and only then permits `switch-to-configuration` to proceed, with a post-switch unit that uncordons after the node reports Ready.
That would make even a parallel `clan machines update` self-serializing.
It fails on four points:

1. etcd is the hard case, and a `Lease` cannot express it.
   The lease serializes machines, but quorum safety is a cluster-level judgment ("is any other member already unhealthy?") wedged into a node-local script that talks to the apiserver through the very VIP whose backend is about to restart.
1. Clan surfaces an inhibited switch as a "reboot required" style error.
   With three control-plane machines updated in parallel, two of them fail with that message and must be retried, so the operator ends up hand-sequencing anyway, with worse diagnostics.
   `--no-check` also silently defeats the entire guard.
1. Bootstrap deadlocks.
   The first install has no apiserver to acquire a lease from, so every inhibitor needs a "cluster not up yet" escape hatch, which is precisely the hole that makes the guarantee soft.
1. A drain can take minutes, and a multi-minute block inside `switch-to-configuration` is miserable to observe and interacts badly with clan's single activation retry.

The clan operator supersedes the one salvageable piece of this design (a worker-only self-drain hook): quorum logic and drain ordering live in one cluster-aware controller instead of node-local scripts, and nothing blocks inside activation.

### In-cluster pull operator

The rejection is specific to designs that watch a flake ref and build inside the cluster.
Those invert the trust model (the cluster fetches its own configuration, so it needs deploy keys and ref plumbing), duplicate clan's transport, and require a nix store and evaluation in a pod.
The clan operator in phase 4 shares none of that: it consumes an evaluated plan applied through inoculant and drives clan's existing build-on-target pipeline.

## Version Model

### kubepkgs as the version source

cairn takes `kubepkgs` as a flake input, injected into the services via `importApply` the same way `a2b` and `inoculant` are (see `modules/service/AGENTS.md`), with coverage added in `checks/consumer-services.nix` since input-closing services are otherwise invisible to CI.

kubepkgs ships each supported Kubernetes minor as a package set of individually built components: `kubectl`, `kubeadm`, `kubelet`, `kube-apiserver`, `kube-controller-manager`, `kube-scheduler`, and `kube-proxy`, plus SIG projects and a `deps` roster carrying `etcd`, `etcdctl` and `etcdutl`, all pinned in `packages.json`.

The nixpkgs `services.kubernetes` module takes a single combined package (`services.kubernetes.package`) and expects every component under its `bin/`, plus a `pause` passthru derivation that `kubelet.nix` wraps into the sandbox image.
kubepkgs ships exactly that shape per minor as `kubernetes`, a `symlinkJoin` of the core binaries with its own `pause` as the passthru, and the kubelet service sets it directly, so a pinned machine's Kubernetes closure comes entirely from kubepkgs.

### Options

Declared in `flakeModules/cluster/options.nix` and threaded through `flakeModules/cluster/lower.nix` into the apiserver, kubelet, and etcd service settings:

- `cairn.clusters.<name>.versions.kubernetes` (`nullOr str`, e.g. `"1.35"`): selects the kubepkgs minor.
  `null` (the default) follows `pkgs.kubernetes` from nixpkgs, preserving the zero-config behavior.
- `cairn.clusters.<name>.versions.kubernetesPackage` (`nullOr package`): escape hatch for a fully custom combined package; mutually exclusive with `versions.kubernetes`.
- `cairn.clusters.<name>.versions.etcdPackage` (`nullOr package`): overrides the etcd server the minor selects, for pinning etcd independently of the Kubernetes version.
  Members otherwise run the pinned minor's etcd from kubepkgs' `deps` roster, and `etcdctl`/`etcdutl` on their PATH come from the same place.
  Unpinned clusters still follow nixpkgs' `pkgs.etcd`, which carries all three binaries in one package.
- CoreDNS follows the same pin: kubeadm ties a CoreDNS version to each minor, so the image is built from the minor's `deps.coredns`.
  `services.coredns.package` overrides it, and unpinned clusters follow nixpkgs' `pkgs.coredns`.

Consumers hand-writing an inventory get the same knobs as service settings, per the usual two-file rule for the option tree.

### Skew rules

The Kubernetes version skew policy constrains everything below:

- kubelet may be up to three minors behind the apiserver, never ahead.
- The apiserver moves one minor at a time.
- etcd members restart one at a time, preserving quorum.

A version bump moves every component on a machine together, the same shape as upgrading a kubeadm node.
Rolling control-plane machines first and workers second therefore satisfies skew automatically, provided machines move one at a time and the bump is a single Kubernetes minor.

Two eval-time guards enforce this:

- An assertion that the configured kubelet minor is not ahead of the apiserver minor (exports are usable at eval time, so the check spans services).
- A multi-minor bump of `versions.kubernetes` fails evaluation with a pointer to the one-minor-at-a-time procedure.

A multi-minor upgrade is a sequence of single-minor upgrades: bump `versions.kubernetes` from N to N+1, run the orchestrator, commit, repeat.
Each commit is a valid rollback target.
Apiserver minor downgrades are unsupported upstream, which bounds the rollback story below.

Per-component packages also make same-machine skew possible in principle (apiserver ahead of kubelet on a single-node cluster, via unit `ExecStart` overrides).
That is noted as a possible extension and deliberately out of scope.

## Phased Implementation

### Phase 0: hardening

Pure nix changes worth landing regardless of the rest of the design.
Implemented except for the etcd bullet.

- **HAProxy readiness checks** (`modules/service/loadbalancer/control-plane.nix`): replace `option tcp-check` with `option httpchk GET /readyz` and `http-check expect status 200` against the apiserver backends on their real port, so a backend drops out of rotation when the apiserver is unready, not merely unreachable.
- **keepalived tracks apiserver health** (same file): add a track script curling the local apiserver's `/readyz`, with a weight large enough (60, against priorities 150/100/50) that a node whose apiserver is down loses the VIP election.
  Without this the VIP only moves when keepalived itself dies, so restarting the apiserver on the VIP holder blackholes the cluster for the duration.
  Both behaviors get options in `modules/service/loadbalancer/options.nix` (`healthCheck.enable` defaulting to `true`, probe interval, weight) so the eval checks can assert on them.
- **Bulk updates become inert** (`flakeModules/cluster/lower.nix`): set `clan.core.deployment.requireExplicitUpdate = true` on every cairn machine, exposed as a cluster-level option defaulting to `true`.
  This is the single most important safety change: a bare `clan machines update` restarts every etcd member and apiserver simultaneously, and this one line makes that a no-op for cluster machines, forcing the per-machine invocation the orchestrator performs.
- **etcd rejoins instead of re-initializing** (`modules/service/etcd/member.nix`): steady-state machines run with `initialClusterState = "existing"`; only bootstrap uses `"new"`.
  Outstanding: the option exists and is threaded through the lowering, but it defaults to `"new"` and nothing distinguishes bootstrap from steady state.

### Phase 1: version surface

The kubepkgs input, the `versions.*` options, the `symlinkJoin` lowering, and the skew assertions described above.
Implemented.

### Phase 2: the orchestrator

`cairn-upgrade`, a Go CLI in `pkgs/upgrade/` built with `buildGoModule`.
It talks to the cluster through client-go, etcd's client and kubectl's drain library rather than shelling out to their CLIs, and execs only `nix eval` for the plan, the clan CLI to deploy and `ssh` to roll back.
cairn's flake module adds it to every consumer flake as `packages.cairn-upgrade`, so a consumer runs `nix run .#cairn-upgrade` from its own flake.

The machine ordering comes from the same evaluation the cluster is built from, not a hand-maintained list.
`flakeModules/cluster/plan.nix` emits `cairn-upgrade-plan.<cluster>` (`nix eval .#cairn-upgrade-plan --json`): the apiserver port, and an ordered list of machines, each with its `ip`, `targetHost`, which of etcd, apiserver and kubelet it runs, whether it is drained, and the minor its kubelet should report.
Control-plane machines (any machine running etcd or the apiserver) come first, by ascending keepalived priority so the default VIP holder goes last and the VIP moves once, then workers.

The run:

1. An etcd snapshot from the first member that will give one, written to `--snapshot-dir`.
1. For each machine, serially:
   - Pre-gate: every *other* etcd member healthy and every *other* apiserver answering `/readyz` on its own port rather than through the VIP.
     This is the quorum-loss guard: an unhealthy peer stops the rollout before anything goes down.
     The machine about to update is only reported, since updating it may be the fix.
   - For a schedulable machine (every worker, and a `schedulable` control-plane machine): cordon, then drain as `kubectl drain --ignore-daemonsets --delete-emptydir-data` would.
     A failed drain uncordons the machine again and stops before updating it.
   - `clan machines update <machine>`.
   - Post-gate, each with a timeout: the machine's etcd member healthy, its `/readyz` 200, and its node Ready with the kubelet at the pinned minor.
     Because etcd and the apiserver are colocated, per-machine serialization satisfies the etcd one-member-at-a-time rule and the apiserver-before-kubelet ordering at once.
   - Uncordon, if it was drained.
     A failed post-gate leaves the machine cordoned.

Every gate runs from the operator's machine, so nothing new has to be deployed before the first rollout.
Every gate uses the current kubeconfig context: the apiservers are probed with its credentials, and etcd is reached with its client certificate, which cairn's CA signed and etcd therefore accepts; `ETCDCTL_CACERT`, `ETCDCTL_CERT` and `ETCDCTL_KEY` override it.

Flags: `--only <machine>` (repeatable) and `--from <machine>` to resume a rollout mid-way, `--skip-drain`, `--no-snapshot`, `--timeout`, `--dry-run` to print the plan and gates without acting, `--rollback <machine>`, and `--plan <file>` to read a plan without evaluating the flake.
Any gate failure stops the rollout before the next machine and says which gate failed.

The package's Go tests cover the sequencing and gates against a fake cluster.
`checks/flake-module.nix` asserts the plan's order and drain flags for `examples/ha-cluster` and runs `--dry-run` against it.

The gate and sequencing logic is written to be hosted by the phase 4 operator later: the rollout loop depends only on the `Cluster` and `Deployer` interfaces in `pkgs/upgrade/rollout.go`, so the operator can reuse it with in-cluster implementations.

### Phase 3: runbook

The manual procedure in this document, kept in sync with the orchestrator.

### Phase 4: the clan operator

A controller running in the cluster, delivered by inoculant the same way flux is, reconciling a `ClusterUpgrade` custom resource.

- `spec` carries the target version and the ordered machine list, generated from the same eval data as the cluster: the `cairn-upgrade-plan` JSON becomes the CRD spec and is applied through inoculant, so the operator never evaluates nix and never sees the flake.
- The reconcile loop is the phase 2 sequence hosted in a controller: pre-gate, `clan machines update <machine>`, post-gate, advance a status cursor.
  Conditions and events make the rollout resumable and observable through `kubectl get clusterupgrade`.
- This closes the GitOps loop: a version bump merges to git, flux applies the updated manifests, the operator rolls the fleet.
  No workstation in the loop, which the CLI can never offer.
- The coordination primitives the CLI approximates with polling (leases, watches, retries with backoff, node health) are native here.
- The self-upgrade paradox is handled the way Cluster API's control-plane provider handles it: leader election moves the operator off the machine being updated, and clan's boot-first activation bounds the damage of a failed switch.
  Builds happen on the target per clan's pipeline, so the operator pod needs no nix store.

**Open design problem: credential blast radius.**
Driving `clan machines update` requires root SSH to every machine and the vars material that otherwise never leaves the operator's workstation.
Placing that in a pod is the strongest argument against the operator and the reason it is the last phase.
The candidate mitigation is a dedicated key pair whose public key is constrained with a `command=` forced invocation of the update entry point, combined with pre-generated vars so no secret generation happens in-cluster.
This document does not resolve it; the operator does not ship until it is resolved.

## Rollback

- **Single machine.**
  Clan runs `switch-to-configuration boot` before switching live, so the previous generation is always registered in the bootloader.
  `--rollback <machine>` runs, over SSH, `nix-env --profile /nix/var/nix/profiles/system --rollback && /nix/var/nix/profiles/system/bin/switch-to-configuration switch`; the worst case is a reboot into the previous boot entry.
  Safe at any time.
- **Fleet.**
  `git revert` the version bump and re-run the orchestrator.
  Only safe before the first control-plane machine's post-gate passed, because apiserver minor downgrades are unsupported once the new version has written to etcd.
  Past that point, recovery is the step-0 etcd snapshot: restore it, then roll the machines back generation by generation.

| Situation | Action |
| --- | --- |
| Gate failed on machine N, others untouched | Fix or `--rollback` machine N; rollout never advanced |
| Regret after first control-plane post-gate passed | Roll forward if possible; otherwise etcd snapshot restore plus per-machine generation rollback |
| Worker misbehaving after upgrade | `--rollback` that worker; skew allows old kubelet against new apiserver |

## Manual Runbook

The sequence the orchestrator automates, for when it is unavailable.
It assumes Phase 0 has landed.

1. Take an etcd snapshot: `etcdctl snapshot save` against any healthy member.
1. Bump the version (one minor at most) and commit.
1. For each control-plane machine in turn:
   1. Verify every etcd member is healthy and every apiserver answers `/readyz`.
      Do not proceed if any other machine is unhealthy.
   1. `clan machines update <machine>`.
   1. Wait until the local etcd member is healthy, `/readyz` returns 200, and `kubectl get nodes` shows the node Ready at the target version.
1. For each worker in turn: cordon, drain, `clan machines update <machine>`, wait for Ready at the target version, uncordon.
1. Verify cluster health end to end (`kubectl get nodes`, workloads rescheduled, CoreDNS serving).

## Mechanism Choices

| Concern | Mechanism | Why |
| --- | --- | --- |
| Deploy transport, atomicity, boot entries | clan, unchanged | Already correct; duplicating it buys nothing |
| Preventing parallel quorum loss | pure nix (`requireExplicitUpdate`) | One line, total coverage |
| VIP and backend health | pure nix (HAProxy, keepalived config) | Static config, no runtime logic needed |
| Version selection and skew guards | pure nix (kubepkgs + options + assertions) | Eval-time facts; exports work here |
| Cross-machine ordering, health gates, drain | new tool (flake app, later hosted in the operator) | Runtime cluster state; clan has no primitive for it and should not grow one |
| GitOps-driven rollouts | clan operator + flux + inoculant | Closes the git-to-fleet loop; the CLI cannot |
| In-cluster manifests during upgrade | inoculant, unchanged | Content-addressed re-fire already does this; it must not become a coordinator |
| Rollback | nix generations + git | Already present; the tool only fronts it |

kubepkgs' SIG packages are cairn addons delivered through inoculant, versioned in lockstep with the cluster minor ([#78](https://github.com/UnstoppableMango/cairn/issues/78)).
`metrics-server` and `kube-state-metrics` are implemented.
`external-dns` is not one of them: it depends on a DNS provider and belongs to Flux (`.out-of-scope/provider-specific-addons.md`).
Neither falls back to nixpkgs: it ships no metrics-server, and its kube-state-metrics is not tied to a Kubernetes minor, so an unpinned cluster takes kubepkgs' newest.

## Testing

- **Eval checks** (`checks/flake-module.nix`, `checks/consumer-services.nix`): the new loadbalancer health-check settings, `requireExplicitUpdate` present in the lowered inventory, `versions.*` threading into service settings, the skew assertion firing on a deliberately bad pin, and the shape and ordering of the upgrade-plan JSON (control plane before workers).
- **VM tests**: a single-node subtest that kills the apiserver and asserts the HAProxy backend goes down and `/readyz` gating fails; an HA VM test that pre-stages two generations one patch apart, flips one control-plane node between them, and asserts the other apiservers stay ready and etcd keeps quorum.
  That is the exact restart the orchestrator gates on, exercised without clan-over-SSH inside the test.
  The orchestrator itself gets a `--dry-run` test against the evaluated plan JSON.
- **`examples/ha-cluster`** remains the manual end-to-end proving ground for a real upgrade run.
