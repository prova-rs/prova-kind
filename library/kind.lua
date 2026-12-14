---@meta kind
--- prova-kind — provision a real Kubernetes cluster (kind) as a topology.
---
--- Editor-only type stub for `require("kind")`: it gives consumers completion and signatures
--- and ships nothing at runtime. Keep it in sync with init.lua's public API as the package grows.

---@class prova.KindCluster
---@field name string        # the kind cluster name (also its Docker container name prefix)
---@field kubeconfig string  # absolute path to this cluster's kubeconfig — pass to anything you boot
---@field context string     # "kind-<name>" — the context every :kubectl call pins
---@field dir string         # the temp dir holding the kubeconfig and any applied manifests
local KindCluster = {}

--- Run `kubectl` against THIS cluster (kubeconfig + context pinned). Raises on a non-zero exit,
--- carrying stderr.
---@param argv string[]
---@param run_opts prova.ShellOpts?
---@return string stdout
function KindCluster:kubectl(argv, run_opts) end

--- Like `:kubectl` but returns the raw result instead of raising — for when a non-zero exit is the
--- expected answer.
---@param argv string[]
---@param run_opts prova.ShellOpts?
---@return prova.ShellResult
function KindCluster:try_kubectl(argv, run_opts) end

--- Run `helm` against THIS cluster (`--kubeconfig` + `--kube-context` pinned). Raises on a non-zero
--- exit, carrying stderr. Needs `helm` on PATH; gate the proof with `requires = { "helm" }`.
---@param argv string[]
---@param run_opts prova.ShellOpts?
---@return string stdout
function KindCluster:helm(argv, run_opts) end

--- Like `:helm` but returns the raw result instead of raising.
---@param argv string[]
---@param run_opts prova.ShellOpts?
---@return prova.ShellResult
function KindCluster:try_helm(argv, run_opts) end

--- Make a locally-built image available to the cluster's nodes (`kind load docker-image`).
--- Without this, a Pod referencing a local tag fails ImagePullBackOff.
---@param ref string
---@return prova.KindCluster
function KindCluster:load_image(ref) end

--- `kubectl apply` with this YAML (multi-document accepted).
---@param yaml string
---@return prova.KindCluster
function KindCluster:apply(yaml) end

--- `kubectl apply -f <path>` — a file or a directory of manifests.
---@param path string
---@return prova.KindCluster
function KindCluster:apply_file(path) end

--- `kubectl wait` — the readiness primitive. `target` may carry a selector ("pod -l app=op").
---@param condition string
---@param target string
---@param wait_opts { timeout?: string, namespace?: string }?
---@return prova.KindCluster
function KindCluster:wait(condition, target, wait_opts) end

--- Forward a cluster-side port to a free host port; returns the base URL once it answers.
---@param target string
---@param remote_port integer
---@param fwd_opts { namespace?: string, timeout?: string, probe?: string }?
---@return string base_url
function KindCluster:port_forward(target, remote_port, fwd_opts) end

--- Pod logs for a target. Never raises — diagnostic only. `previous` reads the last terminated
--- run; `container` names one container.
---@param target string
---@param log_opts? { namespace?: string, tail?: integer, previous?: boolean, container?: string }
---@return string
function KindCluster:logs(target, log_opts) end

--- The cluster's node container names, sorted.
---@return string[]
function KindCluster:nodes() end

--- Run `argv` on one of the cluster's nodes (`docker exec`). Returns stdout; raises with stderr.
--- Refuses any container that isn't one of `:nodes()`.
---@param node string
---@param argv string[]
---@param exec_opts? { stdin?: string, timeout?: string }
---@return string
function KindCluster:node_exec(node, argv, exec_opts) end

--- Like `:node_exec`, but returns the raw result instead of raising on the command's exit.
---@param node string
---@param argv string[]
---@param exec_opts? { stdin?: string, timeout?: string }
---@return prova.ShellResult
function KindCluster:try_node_exec(node, argv, exec_opts) end

--- Nodes, pods, events, each kind in `resources`, and each workload's last and previous logs (every
--- container, prefixed), as one text, each part headed by the kubectl command that read it. One
--- bound for the whole call (`timeout`, default "120s"); `namespace` scopes only the logs. Never raises.
---@param diag_opts? { resources?: string[], workloads?: string[], namespace?: string, tail?: integer, timeout?: string }
---@return string
function KindCluster:diagnose(diag_opts) end

local kind = {}

--- Provision a disposable kind cluster; deleted on `ctx` teardown.
---@param ctx any
---@param opts { name?: string, image?: string, config?: string, timeout?: string, wait?: string }?
---@return prova.KindCluster
function kind.cluster(ctx, opts) end

--- One `diagnose` section's body from a `pcall`ed `shell.run`: its stdout, and when it failed,
--- the failure after it.
---@param ok boolean
---@param res prova.ShellResult|string
---@return string
function kind.diagnose_body(ok, res) end

--- Whether a kind cluster of this name already exists.
---@param name string
---@return boolean
function kind.exists(name) end

--- The names of every kind cluster currently on this machine.
---@return string[]
function kind.clusters() end

return kind
