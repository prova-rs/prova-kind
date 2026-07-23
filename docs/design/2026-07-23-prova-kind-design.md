# prova-kind design

**Date:** 2026-07-23
**Status:** Approved, pending implementation
**Scope:** v1 of the `kind` plugin — provision a Kubernetes-in-Docker cluster as a Prova topology.

## Purpose

`prova-kind` stands up a disposable [kind](https://kind.sigs.k8s.io/) cluster and hands back a
kubeconfig plus a small, driveable handle. That is its entire job.

It does **not** drive Kubernetes. Applying manifests, querying resources, waiting for rollouts, and
port-forwarding all belong to `prova-kubernetes`, which accepts any kubeconfig and therefore works
against kind, EKS, a shared dev cluster, or anything else. The two plugins compose; neither depends
on the other.

## Decisions

| Decision | Choice | Rationale |
|---|---|---|
| Plugin boundary | kind = cluster lifecycle only; kubernetes = all driving | Single responsibility; `prova-kubernetes` stays useful against non-kind clusters |
| Cluster lifecycle | Always fresh, always torn down. No reuse, no adoption | No hidden state — a proof can never pass against a cluster someone else dirtied. Speed comes from Prova's warm mode (`prova start` / MCP `up`), not from reuse |
| Network vantage | Runner-vantage only | Reaching a workload is `kubectl port-forward`, which is `prova-kubernetes`' job and works against any cluster. Keeps `--config` generation out of v1 |
| API shape | Single factory, rich handle | Mirrors `prova-parallels`, the one proven topology plugin in the org, so consumers meet a familiar shape |
| Unique naming | Derived from `ctx:tempdir()` basename | `os.time()` has 1-second resolution and collides under `--jobs`; the tempdir basename is `prova-<pid>-<nanos>-<counter>` |

### Deferred (tracked separately, not in v1)

- **Multi-node clusters** — needs `--config` YAML generation for N control-plane + M workers.
- **`--retain` on failure** — deliberately leaks a cluster; needs an env-var gate (`PROVA_KIND_RETAIN=1`) to coexist with the always-torn-down rule.
- **`extraPortMappings`** — same `--config` machinery; unnecessary once port-forward lands in `prova-kubernetes`.
- **Pluggable `prova.containerized` backend** — the idea that a resource plugin (postgres, redis, …) could be backed by a kind cluster instead of a bare container, keeping one API. This requires a backend seam in **prova core** and is an upstream RFC, not a `prova-kind` change. v1 must not preclude it: the cluster handle and kubeconfig are exactly what such a backend would consume.

## Architecture

One namespace table, one factory, advertised as a topology so every verb (`prova up`, `prova start`,
`prova watch`, MCP warm `up`/`run`/`down`) works over a single definition.

```toml
[[plugin.topologies]]
name     = "cluster"
factory  = "cluster"
requires = ["kind", "docker"]
```

`requires` is the environment gate: without the `kind` or `docker` binary on `PATH`, dependent tests
**skip with a reason** rather than failing deep inside the factory.

Verified 2026-07-23 against prova 0.9.0 — bare binary names resolve as capabilities, a missing one
skips with `requires "<name>" (unavailable)`, and skips do not fail the run (exit `0`). Daemon-down
behavior is a separate question, noted under Error handling.

## API

```lua
local kind = require("kind")
local cluster = kind.cluster(ctx, opts?)
```

### Options

| Option | Type | Default | Meaning |
|---|---|---|---|
| `name` | string | generated | Override the generated cluster name |
| `image` | string | kind's default | Full node image, e.g. `kindest/node:v1.31.0` |
| `k8s_version` | string | — | Sugar: expands to `kindest/node:v<version>`. A leading `v` is normalized, so `"1.31.0"` and `"v1.31.0"` both yield `kindest/node:v1.31.0` |
| `timeout` | string | `"120s"` | Passed to `kind create --wait` |

`image` and `k8s_version` are mutually exclusive. Passing both raises immediately, before any shell
call, rather than silently picking one.

### Handle

```lua
{
  name               = "prova-41557-1784836012084426000-0",
  kubeconfig         = "/var/.../prova-.../kubeconfig",  -- path, for KUBECONFIG / --kubeconfig
  kubeconfig_content = "apiVersion: v1\n...",            -- raw bytes, for consumers that want them
  context            = "kind-prova-...",                 -- kubectl context name
  api_url            = "https://127.0.0.1:<port>",       -- runner vantage
  load_image         = function(self, tag) end,
  run                = function(self, argv) end,
}
```

- **`cluster:load_image(tag)`** → `kind load docker-image <tag> --name <name>`. Loads a locally-built
  image into the cluster's nodes with no registry. This is what makes black-box testing your own
  service hermetic: build → load → apply → probe.
- **`cluster:run(argv)`** → escape hatch for a raw `kind` subcommand against this cluster. Runs
  `kind <argv...> --name <name>` — the plugin appends `--name` so the call can never
  accidentally target another cluster. Returns stdout; raises with stderr on a non-zero exit.

## Provisioning sequence

Order is load-bearing:

```
1. validate opts            -- image vs k8s_version conflict raises here; hermetic, no shelling
2. dir  = ctx:tempdir()     -- unique and auto-removed with the scope
   name = "prova-" .. dir:match("([^/]+)$")
   kubeconfig = dir .. "/kubeconfig"
3. ctx:defer(teardown)      -- REGISTERED BEFORE CREATE
4. kind create cluster --name <name> --kubeconfig <path> --wait <timeout> [--image <img>]
5. assert r:ok()            -- kind's stderr embedded in the message
6. read kubeconfig          -- parse `server:` for api_url; context = "kind-" .. name
7. return handle
```

Step 3 precedes step 4 deliberately: a cluster that dies mid-creation is still reaped, because
teardown is already registered. `kind delete cluster` on a nonexistent cluster exits `0` (verified),
so registering early is safe.

### Readiness

`kind create --wait <timeout>` blocks until the control-plane node reports Ready. That is the tool's
own real signal, so no hand-rolled `prova.retry` loop sits on top of it.

The guarantee is **control-plane Ready, not workload-ready**. Consumers who need "my deployment
finished rolling out" use `prova-kubernetes`' wait facet. The README must say this plainly so nobody
mistakes the bar.

## Isolation

Every property here exists to guarantee the plugin cannot disturb a developer's real clusters:

- The cluster name is always generated (or explicitly passed) — never a default like `kind`.
- `--kubeconfig` always points inside the tempdir. `~/.kube/config` is never read or written.
- Teardown deletes **only** `self.name`. It never enumerates or reaps other clusters.

## Error handling

| Failure | Behavior |
|---|---|
| `kind` or `docker` missing from `PATH` | `requires` gate → test skips with a reason, never fails (verified 2026-07-23) |
| Docker binary present but daemon down | **Unverified.** `requires` is known to gate on PATH presence; whether it also probes daemon liveness has not been tested. If it does not, `kind create` fails rather than skipping. Confirm before relying on it in CI |
| `image` and `k8s_version` both passed | Raises immediately, before any shell call |
| Create fails or times out | `assert` with kind's stderr included; deferred teardown reaps the partial cluster |
| `load_image` on a missing tag | Raises with kind's stderr |
| Teardown on an already-gone cluster | Exit `0`, no-op — safe to run twice |

## Testing

### Hermetic proofs — always run, no Docker or kind, sub-millisecond

1. The factory exists and is a function.
2. `image` + `k8s_version` together raises, and the message names both. Provably never reaches
   `shell.run`.

### Gated proofs — `requires = { "kind", "docker" }`

All share **one** cluster through a `Scope.File` fixture, so the suite pays the ~60s cluster cost
once rather than per test.

1. **Provisions** — kubeconfig file exists; `api_url` matches `^https://127%.0%.0%.1:%d+`;
   `context == "kind-" .. name`; `kind get clusters` contains the name.
2. **Isolation** — the kubeconfig path is under the tempdir, and the user's `~/.kube/config` does not
   contain our context. This is the proof that pre-existing clusters are untouched.
3. **`load_image`** — pull `busybox`, load it, assert it is present in the node via
   `crictl images`.

### Known gap

Proving that teardown actually deleted the cluster is not directly possible inside the scope that
owns it — the assertion would run before the thing that cleans up. Resolving it needs an ordered
dependent test or a nested context. Recorded as a v1 gap rather than faked.

### CI

`test.yaml` runs on `ubuntu-latest`, which has Docker but **not** `kind`. Without a change, every
gated proof silently skips in CI and the plugin's real behavior is never exercised there — the wrong
default for a proof-driven framework's own plugin. v1 adds a step installing the `kind` binary before
the self-test so the gated proofs actually run.

## Files

```
prova-kind/
  prova.toml            # [plugin] + [[plugin.topologies]] advertisement
  init.lua              # the namespace table — the whole implementation, ~120 lines
  library/kind.lua      # LuaCATS stub — required for introspection and IDE completion
  proofs/kind_test.lua  # hermetic + gated proofs
  .github/workflows/test.yaml  # + kind install step
```
