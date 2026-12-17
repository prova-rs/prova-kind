# prova-kind

A package for [Prova](https://github.com/prova-rs/prova) — provision a real Kubernetes cluster
([kind](https://kind.sigs.k8s.io): Kubernetes-IN-Docker) as a topology.

A cluster is where you black-box test what only a control plane can host: an operator's reconcile
loop, a CRD's admission path, a Helm chart's probes as the kubelet actually reads them.

## Why a real cluster, not a mocked API server

A Kubernetes client does discovery, then opens long-lived watches with `resourceVersion`
bookkeeping. Faking that faithfully costs more than running the real thing — and a proof against a
fake API server stops being evidence that the operator works. `kind` is the real control plane,
disposable, in Docker.

## Use it

Declare it in your project's `prova.toml` (prova 0.30.32 or later), pinned to a released tag:

```toml
[dependencies]
kind = "prova-rs/prova-kind@v1"
```

```lua
local kind = require("kind")

-- One cluster per file: creating one costs ~30s, so share it across proofs.
local cluster = prova.fixture("cluster", Scope.File, function(ctx)
  return kind.cluster(ctx)                     -- deleted on scope teardown
end)

prova.test("the operator serves its probes", { requires = { "kind", "kubectl", "docker" } }, function(t)
  local c = t:use(cluster)

  c:load_image("my-operator:test")             -- else: ImagePullBackOff
  c:apply(deployment_yaml)
  c:wait("condition=Available", "deploy/my-operator")

  local url = c:port_forward("deploy/my-operator", 9090)
  t:expect(http.get(url .. "/healthz").status):equals(200)
end)
```

Or advertise it as a topology `prova up` can stand up:

```toml
[topologies]
cluster = { package = "kind", topology = "cluster" }
```

## API

`kind.cluster(ctx, opts?)` → a cluster handle. `opts`: `name`, `image` (node image — pins the K8s
version), `config` (a kind Cluster config YAML for multi-node / port mappings), `wait`, `timeout`.

| Method | Does |
|---|---|
| `:kubectl(argv, opts?)` | run kubectl against this cluster; returns stdout, raises with stderr |
| `:try_kubectl(argv, opts?)` | same, but returns the raw `ShellResult` — for when non-zero is the expected answer |
| `:helm(argv, opts?)` | run helm against this cluster (`--kubeconfig` + `--kube-context` pinned); returns stdout, raises with stderr. Gate with `requires = { "helm" }` |
| `:try_helm(argv, opts?)` | same, but returns the raw `ShellResult` |
| `:load_image(ref)` | `kind load docker-image` — makes a host-built image resolvable on the nodes |
| `:apply(yaml)` / `:apply_file(path)` | `kubectl apply` (multi-document YAML accepted) |
| `:wait(condition, target, opts?)` | `kubectl wait` — readiness, never a sleep |
| `:port_forward(target, port, opts?)` | tunnel to a free host port; returns the base URL once it answers |
| `:logs(target, opts?)` | pod logs (`namespace`, `tail`, `previous` for the last terminated run, `container`); never raises (diagnostics must not mask the failure being diagnosed) |
| `:nodes()` | the cluster's node container names, sorted |
| `:node_exec(node, argv, opts?)` | run `argv` on one of the cluster's nodes (`docker exec`, `stdin` fed); returns stdout, raises with stderr. Refuses any container that isn't one of `:nodes()` |
| `:try_node_exec(node, argv, opts?)` | same, but returns the raw `ShellResult` (still refuses a non-node) |
| `:diagnose(opts?)` | one text: nodes and pods `-o wide`, events, each kind in `resources`, and each of `workloads`' last `tail` log lines and previous run's (every container, each line prefixed with its pod and container). One bound for the whole call (`timeout`, default `"120s"`); `namespace` scopes only the logs. Never raises. A failing test in the cluster's scope gets it attached already (`kind.cluster`'s `diagnose` option sets what it reads; `false` turns it off); call it yourself for a diagnosis mid-test |

Also `kind.exists(name)` and `kind.clusters()`.

Fields: `name`, `kubeconfig`, `context`, `dir`.

### Two guarantees worth knowing

- **The kubeconfig and context are always pinned.** Every `:kubectl` and `:helm` call passes `--kubeconfig` and
  `--context` explicitly, so a proof can never retarget the developer's real cluster through an
  ambient `KUBECONFIG` or current-context.
- **Teardown is registered before creation.** A `kind create` that dies part-way still gets its
  partial cluster deleted. The delete uses the cluster's own kubeconfig, never yours, and a delete
  that fails raises an error instead of leaving the cluster behind silently.

## Requirements

Gated on `kind`, `kubectl`, and a Docker daemon — where any is missing, `prova up` and every test
using the topology skip cleanly rather than failing inside the factory. `helm` is not required.

## Design

The package's contract lives in [`docs/design/contract.md`](docs/design/contract.md), declared as
Prova's spec source in `prova.toml`. Each normative statement there carries a `<!-- claim: id -->`
anchor, and each proof in `proofs/` names the claims it proves with `covers`. CI fails if a claim
has no passing proof, or a proof has no claim. GitHub's Ubuntu runners have `kind`, `kubectl`,
`helm` and Docker, so CI proves every claim against a real cluster.

## Develop

```bash
prova                        # self-test: hermetic tier always, live tier where kind+docker exist
prova package lint init.lua  # check the namespacing grammar
prova attest                 # every claim proven by a proof that passed in the last run
prova specs backfill         # every proof backed by a claim
```

The self-test has two tiers: **hermetic** (the surface exists and is shaped right — the bar this
package must clear on any machine) and **live** (a real cluster is created, driven, torn down).
When you change the API, update the contract first, then the proof that covers the claim, then the
code.

The **Test** workflow runs the self-test on every push; the **Release** workflow (dispatched
manually) tags the next version so consumers can pin `prova-rs/prova-kind@vX.Y.Z`.

MIT licensed.
