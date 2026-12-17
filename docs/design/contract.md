# Contract

This document states what `prova-kind` guarantees to the projects that depend on it. It is the
package's spec.

Each normative statement carries a `<!-- claim: id -->` anchor. A proof in `proofs/` names the claims
it proves with `covers`. `prova attest` fails on a claim that no passing proof covers, and `prova
specs backfill` fails on a proof that no claim backs.

The live proofs need `kind`, `kubectl` and a Docker daemon, and the Helm proofs also need `helm`.
GitHub's Ubuntu runners have all four, so CI proves every claim.

## The namespace

<!-- claim: namespace -->
`require("kind")` returns a table with three functions: `cluster`, `exists` and `clusters`.

## Provisioning a cluster

<!-- claim: creates-a-cluster -->
`kind.cluster(ctx, opts)` creates a kind cluster and returns a handle once the cluster's API server
answers. The handle carries the cluster's `name`, its `kubeconfig` file and its `context`, which is
`kind-` followed by the name.

<!-- claim: cluster-names -->
Without `opts.name`, the cluster is named `prova-kind-` followed by a suffix that is unique to the
call, so concurrent suites don't collide. With `opts.name`, the cluster takes that name.

<!-- claim: teardown -->
The cluster is deleted when `ctx`'s scope ends. The deletion is registered before the cluster is
created, so a create that fails part-way is cleaned up too. The deletion uses the cluster's own
kubeconfig and never edits the user's, and a deletion that fails raises an error instead of leaving
the cluster behind silently.

<!-- claim: pinned-context -->
Every `kubectl` and `helm` call the handle makes names the handle's own kubeconfig and context. It
never uses the ambient `KUBECONFIG` or the user's current context, so a proof can't reach another
cluster.

## Driving the cluster

<!-- claim: kubectl -->
`cluster:kubectl(argv)` runs `kubectl` and returns its standard output. When `kubectl` fails, it
raises an error that includes `kubectl`'s standard error.

<!-- claim: try-kubectl -->
`cluster:try_kubectl(argv)` runs `kubectl` and returns the result without raising, so a caller can
treat a failure as the expected answer.

<!-- claim: apply-and-wait -->
`cluster:apply(yaml)` applies a manifest, and `cluster:wait(condition, target, opts)` returns once
`kubectl wait` sees the condition. `wait` accepts a target with a selector, such as
`pod -l app=x`.

<!-- claim: load-image -->
`cluster:load_image(ref)` copies an image from the host's Docker daemon to every node, and returns
only once each node's container runtime lists it, so a Pod that uses the image can't fail with
`ImagePullBackOff`.

<!-- claim: port-forward -->
`cluster:port_forward(target, port, opts)` forwards a cluster port to a free host port and returns
`http://127.0.0.1:PORT`. It returns only once a request through the tunnel gets an HTTP answer, and
`opts.namespace` selects the target's namespace.

<!-- claim: logs-never-raise -->
`cluster:logs(target)` returns the target's logs, and returns an empty string instead of raising
when it can't read them.

<!-- claim: logs-previous-and-container -->
`cluster:logs(target, { previous = true })` returns the logs of the container's last terminated run,
where a crash loop's cause is, and `{ container = name }` reads one container of a multi-container
pod.

<!-- claim: nodes -->
`cluster:nodes()` returns the names of the cluster's node containers, sorted.

<!-- claim: node-exec -->
`cluster:node_exec(node, argv, { stdin })` runs `argv` on one of the cluster's nodes and returns its
standard output, raising on failure with its standard error; `stdin` feeds the command.
`cluster:try_node_exec` returns the result without raising on the command's exit. Both refuse, by
name, a container that isn't one of `cluster:nodes()`, before running anything.

<!-- claim: diagnose -->
`cluster:diagnose{ resources, workloads, namespace, tail, timeout }` returns one text holding the
cluster's nodes and pods (`-o wide`), its events, each resource kind in `resources`, and for each
workload in `workloads` its last `tail` log lines (default 100) and its previous run's (read in `namespace`,
which scopes only the logs: nodes, pods, events and resources are read across all namespaces), every container
of the pod, each line prefixed with its pod and container. A container with no previous run never
hides one that has. Each part is headed by the `kubectl` command that read it. The whole call has one
bound, `timeout` (default 120 s), and a part it didn't reach says so. It never raises: a part that
fails keeps what it read and says why after it (`kind.diagnose_body` formats each section).

<!-- claim: diagnose-on-failure -->
`kind.cluster(ctx, opts)` registers `ctx:on_failure`: each test that fails in `ctx`'s scope gets
`cluster:diagnose(opts.diagnose)` attached as `kind-<name>-diagnose.txt`, before teardown deletes the
cluster. Its bound defaults to 50 s, inside the handler's 60 s budget. `opts.diagnose = false` attaches
nothing.

<!-- claim: helm -->
`cluster:helm(argv)` runs `helm` against the cluster and returns its standard output, raising on
failure. `cluster:try_helm(argv)` returns the result without raising.

## Inspecting clusters

<!-- claim: exists -->
`kind.exists(name)` returns `true` when a kind cluster with that name exists, and `false`
otherwise, including when `kind` isn't installed.

<!-- claim: clusters -->
`kind.clusters()` returns the names of the kind clusters on the machine as a list. With no
clusters, or without `kind`, the list is empty.
