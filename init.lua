-- prova-kind — provision a real Kubernetes cluster (kind: Kubernetes-IN-Docker) as a Prova topology.
--
-- A cluster is where you black-box test what only a control plane can host: an operator's
-- reconcile loop, a CRD's admission path, a Helm chart's probes as the kubelet actually reads
-- them. This drives the `kind` / `kubectl` CLIs through `shell.run` — the same shape as the
-- docker-exec packages, just a different CLI — and is gated by `requires = { "kind", "docker" }`
-- in the advertisement (prova.toml), so a machine without them skips cleanly rather than failing
-- deep inside a factory.
--
--   local kind = require("kind")
--   local c = kind.cluster(ctx)                     -- create; deleted on scope teardown
--   c:load_image("my-operator:test")                -- make a locally-built image visible to nodes
--   c:apply(manifest_yaml)                          -- kubectl apply -f -
--   c:helm({ "install", "rel", "./chart", "--wait" }) -- helm, kubeconfig + context pinned
--   c:wait("condition=Available", "deploy/op")      -- readiness, never a sleep
--   local url = c:port_forward("deploy/op", 9090)   -- "http://127.0.0.1:<free port>"
--   http.get(url .. "/healthz")
--
-- WHY A WHOLE CLUSTER, NOT A MOCKED API SERVER: a Kubernetes client does discovery, then opens
-- long-lived watches with resourceVersion bookkeeping. Faking that faithfully costs more than
-- running the real thing, and a proof against a fake API server stops being evidence that the
-- operator works. `kind` is the real control plane, disposable, in Docker.

local kind = {}

-- A cluster name unique per invocation, so concurrent suites never collide. kind names become
-- Docker container names and a kubeconfig context, so keep them to [a-z0-9-].
local seq = 0
local function next_seq()
  seq = seq + 1
  return seq
end

local function unique_name(prefix)
  return string.format("%s-%d-%d", prefix or "prova", os.time(), next_seq())
end

-- `kubectl` with this cluster's kubeconfig AND context pinned. Never relies on the ambient
-- KUBECONFIG or the user's current-context: a proof that silently retargets the developer's
-- production cluster is the one failure mode this package must make impossible.
local function kubectl_argv(cluster, argv)
  local cmd = { "kubectl", "--kubeconfig", cluster.kubeconfig, "--context", cluster.context }
  for _, a in ipairs(argv) do
    cmd[#cmd + 1] = tostring(a)
  end
  return cmd
end

-- `helm` pinned the same way. Helm spells the context flag `--kube-context`.
local function helm_argv(cluster, argv)
  local cmd = { "helm", "--kubeconfig", cluster.kubeconfig, "--kube-context", cluster.context }
  for _, a in ipairs(argv) do
    cmd[#cmd + 1] = tostring(a)
  end
  return cmd
end

--- Provision a disposable kind cluster and return a driveable handle. Teardown (`kind delete
--- cluster`) is tied to `ctx`, and is registered BEFORE creation so a create that dies part-way
--- still has its partial cluster cleaned up.
---
--- @param ctx   the topology/test context (for `:manage` / `:defer`)
--- @param opts  { name?: string, image?: string, config?: string, timeout?: string, wait?: string, diagnose?: table|false }
---              `image`   — node image, e.g. "kindest/node:v1.32.0" (pins the K8s version)
---              `config`  — path to a kind Cluster config YAML (multi-node, extra port mappings)
---              `wait`    — how long `kind create` waits for the control plane (default "120s")
---              `timeout` — ceiling for the create itself (default "300s")
---              `diagnose` — what a failing test in `ctx`'s scope gets attached, as `cluster:diagnose`'s
---                           options (default `{}`: nodes, pods and events); `false` attaches nothing
--- @return      prova.KindCluster
function kind.cluster(ctx, opts)
  opts = opts or {}
  local name = opts.name or unique_name("prova-kind")
  local dir = fs.tempdir()
  local kubeconfig = dir .. "/kubeconfig"

  local cluster = {
    name = name,
    kubeconfig = kubeconfig,
    -- kind always names the context "kind-<cluster name>".
    context = "kind-" .. name,
    dir = dir,
  }

  -- Teardown first: a create that dies half-way still leaves nodes behind, and `kind delete` is
  -- idempotent, so registering early is free and always correct.
  --
  -- The delete names this cluster's own kubeconfig. Without it, kind also edits the user's
  -- ~/.kube/config and takes its lock, so two teardowns at once can contend for that lock and one of
  -- them fail. A failed delete raises, so a leaked cluster is reported instead of left behind.
  ctx:defer(function()
    local res = shell.run({ "kind", "delete", "cluster", "--name", name, "--kubeconfig", kubeconfig })
    -- The temp dir is best-effort: failing to remove it must not hide a failed delete.
    pcall(fs.remove_all, dir)
    assert(res:ok(), "kind delete cluster " .. name .. " failed; the cluster may be left behind:\n"
      .. (res.stderr or ""))
  end)

  local create = { "kind", "create", "cluster", "--name", name, "--kubeconfig", kubeconfig }
  if opts.image then
    create[#create + 1] = "--image"
    create[#create + 1] = opts.image
  end
  if opts.config then
    create[#create + 1] = "--config"
    create[#create + 1] = opts.config
  end
  create[#create + 1] = "--wait"
  create[#create + 1] = opts.wait or "120s"

  local r = shell.run(create, { timeout = opts.timeout or "300s" })
  assert(r:ok(), "kind create cluster " .. name .. " failed:\n" .. (r.stderr or ""))

  --- Run `kubectl` against THIS cluster. Returns stdout; raises on a non-zero exit carrying
  --- stderr — a failed `apply` should say what the API server rejected, not just "failed".
  --- @param argv string[]  e.g. { "get", "pods", "-o", "name" }
  --- @return string stdout
  function cluster:kubectl(argv, run_opts)
    local res = shell.run(kubectl_argv(self, argv), run_opts or {})
    assert(res:ok(), "kubectl " .. table.concat(argv, " ") .. " failed:\n" .. (res.stderr or ""))
    return res.stdout
  end

  --- Like `:kubectl`, but hands back the raw result instead of raising — for cases where a
  --- non-zero exit is the expected answer ("does this resource NOT exist yet?").
  --- @param argv string[]
  --- @return prova.ShellResult
  function cluster:try_kubectl(argv, run_opts)
    return shell.run(kubectl_argv(self, argv), run_opts or {})
  end

  --- Run `helm` against THIS cluster (kubeconfig + context pinned). Returns stdout; raises on a
  --- non-zero exit carrying stderr. Needs `helm` on PATH: gate the proof with
  --- `requires = { "helm" }` alongside the cluster's own requirements.
  --- @param argv string[]  e.g. { "install", "my-release", "./chart", "--wait" }
  --- @return string stdout
  function cluster:helm(argv, run_opts)
    local res = shell.run(helm_argv(self, argv), run_opts or {})
    assert(res:ok(), "helm " .. table.concat(argv, " ") .. " failed:\n" .. (res.stderr or ""))
    return res.stdout
  end

  --- Like `:helm`, but hands back the raw result instead of raising.
  --- @param argv string[]
  --- @return prova.ShellResult
  function cluster:try_helm(argv, run_opts)
    return shell.run(helm_argv(self, argv), run_opts or {})
  end

  --- Make a locally-built image available to the cluster's nodes. Without this, a Pod referencing
  --- a local tag fails ImagePullBackOff — the single most common kind mistake.
  ---
  --- Returning only when the image is *visible to the kubelet* is part of the contract. `kind load`
  --- exits once containerd has imported the archive, but the node's CRI image service lists it only
  --- after its own store syncs — a window a proof (or an immediate `apply`) can lose. It was lost
  --- once, in CI: `kind load` green, `crictl images` still without the ref milliseconds later, and
  --- the same commit passed on rerun. So poll every node until the CRI answers with the ref — the
  --- promise this method exists to make is precisely that ImagePullBackOff cannot happen.
  --- @param ref string  an image ref that exists in the host's Docker daemon
  function cluster:load_image(ref)
    local res = shell.run(
      { "kind", "load", "docker-image", ref, "--name", self.name },
      { timeout = "300s" }
    )
    assert(res:ok(), "kind load docker-image " .. ref .. " failed:\n" .. (res.stderr or ""))

    local nodes = shell.run({ "kind", "get", "nodes", "--name", self.name })
    assert(nodes:ok(), "kind get nodes --name " .. self.name .. " failed:\n" .. (nodes.stderr or ""))
    for node in nodes.stdout:gmatch("[^\r\n]+") do
      prova.retry(function()
        -- Ask the CRI itself (crictl), not containerd — the kubelet pulls through the CRI, so this
        -- is the store that decides between Running and ImagePullBackOff. A bare `name:tag` ref
        -- appears qualified (`docker.io/library/name:tag`), so a plain substring find matches both.
        local images = shell.run({ "docker", "exec", node, "crictl", "images", "-o", "json" })
        return images:ok() and images.stdout:find(ref, 1, true) ~= nil
      end, {
        timeout = "30s",
        message = "image " .. ref .. " loaded but never became visible to the CRI on node " .. node,
      })
    end
    return self
  end

  --- `kubectl apply` with `yaml` written to a temp file. Accepts multi-document YAML.
  --- @param yaml string
  function cluster:apply(yaml)
    local path = string.format("%s/apply-%d.yaml", dir, next_seq())
    fs.write(path, yaml)
    return self:apply_file(path)
  end

  --- `kubectl apply -f <path>` — a file or a directory of manifests.
  --- @param path string
  function cluster:apply_file(path)
    self:kubectl({ "apply", "-f", path })
    return self
  end

  --- `kubectl wait` — the readiness primitive. Retries the real condition; never a sleep.
  --- `target` may carry a selector ("pod -l app=op"), so it is split on whitespace into argv.
  --- @param condition string  e.g. "condition=Available", "condition=Ready"
  --- @param target string     e.g. "deploy/my-operator", "pod -l app=my-operator"
  --- @param wait_opts { timeout?: string, namespace?: string }?
  function cluster:wait(condition, target, wait_opts)
    wait_opts = wait_opts or {}
    local timeout = wait_opts.timeout or "180s"
    local argv = { "wait", "--for=" .. condition }
    for word in tostring(target):gmatch("%S+") do
      argv[#argv + 1] = word
    end
    argv[#argv + 1] = "--timeout=" .. timeout
    if wait_opts.namespace then
      argv[#argv + 1] = "-n"
      argv[#argv + 1] = wait_opts.namespace
    end
    self:kubectl(argv, { timeout = timeout })
    return self
  end

  --- Forward a cluster-side port to a free port on the host and return the base URL. The
  --- forwarder is a spawned process tied to `ctx`, and this does not return until the local port
  --- actually answers — so the caller never races the tunnel.
  ---
  --- `probe` is the path used to decide the tunnel is live (default "/"). Any HTTP answer counts,
  --- including a 404: this is proving the TUNNEL, not the route. Pass a path the target serves if
  --- your app 500s on unknown paths.
  --- @param target string       e.g. "deploy/my-operator", "svc/my-operator"
  --- @param remote_port integer
  --- @param fwd_opts { namespace?: string, timeout?: string, probe?: string }?
  --- @return string base_url  "http://127.0.0.1:<port>"
  function cluster:port_forward(target, remote_port, fwd_opts)
    fwd_opts = fwd_opts or {}
    local local_port = net.free_port()
    local argv = { "port-forward", target, string.format("%d:%d", local_port, remote_port) }
    if fwd_opts.namespace then
      argv[#argv + 1] = "-n"
      argv[#argv + 1] = fwd_opts.namespace
    end

    local proc = shell.spawn(kubectl_argv(self, argv))
    ctx:defer(function()
      proc:stop()
    end)

    -- The tunnel is up when something answers through it. `kubectl port-forward` prints
    -- "Forwarding from ..." before the listener is reliably connectable, so probe, don't parse.
    local base = "http://127.0.0.1:" .. local_port
    local probe = base .. (fwd_opts.probe or "/")
    prova.retry(function()
      -- `retry` polls for a TRUTHY RETURN, so this must return, not merely assert. Any HTTP answer
      -- means the tunnel carried a request end to end — a 404 counts; we are proving the tunnel,
      -- not the route.
      return http.get(probe, { timeout = "2s" }) ~= nil
    end, { timeout = fwd_opts.timeout or "60s" })

    return base
  end

  --- Pod logs for a target — the first thing you want when readiness fails. Never raises: this is
  --- diagnostic, and a failure to read logs must not mask the failure you are diagnosing.
  --- `previous` reads the container's last terminated run (`--previous`), where a crash loop's cause
  --- is; `container` names one container of a multi-container pod (`-c`).
  --- @param target string  e.g. "deploy/my-operator"
  --- @param log_opts { namespace?: string, tail?: integer, previous?: boolean, container?: string }?
  --- @return string
  function cluster:logs(target, log_opts)
    log_opts = log_opts or {}
    local argv = { "logs", target, "--tail=" .. tostring(log_opts.tail or 200) }
    if log_opts.namespace then
      argv[#argv + 1] = "-n"
      argv[#argv + 1] = log_opts.namespace
    end
    if log_opts.container then
      argv[#argv + 1] = "-c"
      argv[#argv + 1] = log_opts.container
    end
    if log_opts.previous then
      argv[#argv + 1] = "--previous"
    end
    return self:try_kubectl(argv).stdout or ""
  end

  --- The cluster's node containers, by name (`kind get nodes`): what `:node_exec` accepts.
  --- @return string[]
  function cluster:nodes()
    local res = shell.run({ "kind", "get", "nodes", "--name", self.name })
    assert(res:ok(), "kind get nodes --name " .. self.name .. " failed:\n" .. (res.stderr or ""))
    local names = {}
    for line in res.stdout:gmatch("[^\r\n]+") do
      names[#names + 1] = line
    end
    table.sort(names)
    return names
  end

  -- `docker exec` into one of THIS cluster's nodes, refusing any other container by name: a
  -- typo'd node must never land a command in some other container on the host.
  local function node_exec_argv(c, node, argv, exec_opts)
    local nodes = c:nodes()
    local known = false
    for _, n in ipairs(nodes) do
      known = known or n == node
    end
    assert(known, string.format("node_exec: %q is not one of cluster %s's nodes (%s)", tostring(node),
      c.name, table.concat(nodes, ", ")))
    local cmd = { "docker", "exec" }
    if exec_opts.stdin ~= nil then
      cmd[#cmd + 1] = "-i"
    end
    cmd[#cmd + 1] = node
    for _, a in ipairs(argv) do
      cmd[#cmd + 1] = tostring(a)
    end
    return cmd
  end

  --- Run `argv` on one of the cluster's nodes (`docker exec`), for a proof that works on a node's
  --- filesystem: moving a data directory between nodes with tar, reading a kubelet file. Returns
  --- stdout; raises on a non-zero exit carrying stderr, and refuses a container that isn't one of
  --- `:nodes()`. `stdin` feeds the command.
  --- @param node string
  --- @param argv string[]
  --- @param exec_opts { stdin?: string, timeout?: string }?
  --- @return string stdout
  function cluster:node_exec(node, argv, exec_opts)
    local res = self:try_node_exec(node, argv, exec_opts)
    assert(res:ok(), "node_exec " .. node .. ": " .. table.concat(argv, " ") .. " failed:\n" .. (res.stderr or ""))
    return res.stdout
  end

  --- Like `:node_exec`, but hands back the raw result instead of raising on the command's exit. It
  --- still refuses a container that isn't one of the cluster's nodes.
  --- @param node string
  --- @param argv string[]
  --- @param exec_opts { stdin?: string, timeout?: string }?
  --- @return prova.ShellResult
  function cluster:try_node_exec(node, argv, exec_opts)
    exec_opts = exec_opts or {}
    return shell.run(node_exec_argv(self, node, argv, exec_opts),
      { stdin = exec_opts.stdin, timeout = exec_opts.timeout or "120s" })
  end

  --- What a failing proof wants to know about the cluster, as one text: its nodes and pods
  --- (`-o wide`), its events, each kind in `resources` (`kubectl get <kind> -A -o wide`), and for
  --- each workload in `workloads` its last `tail` log lines and its previous run's, every container
  --- of the pod, each line prefixed with the pod and container it came from. The whole call has one
  --- bound, `timeout` (default "120s"): a section it didn't reach says so. Never raises: a section
  --- that fails keeps what it read and says why after it, so a diagnosis never masks the failure.
  --- `kind.cluster` already attaches it to each failing test in its scope (`opts.diagnose`); call
  --- it yourself for a diagnosis mid-test.
  --- @param diag_opts { resources?: string[], workloads?: string[], namespace?: string, tail?: integer, timeout?: string }?
  --- @return string
  function cluster:diagnose(diag_opts)
    diag_opts = diag_opts or {}
    local bound = diag_opts.timeout or "120s"
    local seconds = prova.seconds(bound)
    assert(seconds, "diagnose: timeout " .. tostring(bound) .. " is not a duration")
    local deadline = os.time() + seconds
    local out = {}
    local function section(argv)
      local head = "== kubectl " .. table.concat(argv, " ")
      local left = deadline - os.time()
      if left <= 0 then
        out[#out + 1] = head .. "\n(not reached: diagnose's " .. bound .. " bound ran out)"
        return
      end
      local ok, res = pcall(function()
        return shell.run(kubectl_argv(self, argv), { timeout = tostring(math.min(60, left)) .. "s" })
      end)
      out[#out + 1] = head .. "\n" .. kind.diagnose_body(ok, res)
    end
    section({ "get", "nodes", "-o", "wide" })
    section({ "get", "pods", "-A", "-o", "wide" })
    -- creationTimestamp, never lastTimestamp: an event written through the newer events API can
    -- carry a null lastTimestamp, and sorting on a missing field can fail the whole read.
    section({ "get", "events", "-A", "--sort-by=.metadata.creationTimestamp" })
    for _, kind_name in ipairs(diag_opts.resources or {}) do
      section({ "get", kind_name, "-A", "-o", "wide" })
    end
    local tail = tostring(diag_opts.tail or 100)
    for _, w in ipairs(diag_opts.workloads or {}) do
      -- --ignore-errors: a container with no previous run must not end the read before one that has.
      local argv = { "logs", w, "--all-containers", "--prefix", "--ignore-errors", "--tail=" .. tail }
      if diag_opts.namespace then
        argv[#argv + 1] = "-n"
        argv[#argv + 1] = diag_opts.namespace
      end
      section(argv)
      local prev = { table.unpack(argv) }
      prev[#prev + 1] = "--previous"
      section(prev)
    end
    return table.concat(out, "\n")
  end

  -- A failing test in this scope gets the cluster's diagnosis attached, before teardown deletes the
  -- cluster. The handler's budget is at most 60 s, so the diagnosis is bounded inside it.
  if opts.diagnose ~= false then
    local diag = {}
    for k, v in pairs(opts.diagnose or {}) do diag[k] = v end
    diag.timeout = diag.timeout or "50s"
    ctx:on_failure(function(t)
      t:attach("kind-" .. name .. "-diagnose.txt", cluster:diagnose(diag))
    end)
  end

  return cluster
end

--- One `diagnose` section's body from a `pcall`ed `shell.run`: its stdout, and when it failed, the
--- failure said after what it read, so a partial read is never lost. Pure, so a row proves it
--- without a cluster.
--- @param ok boolean   the pcall's first result
--- @param res any      the ShellResult, or the error the pcall caught
--- @return string
function kind.diagnose_body(ok, res)
  if not ok then
    return "(could not run: " .. tostring(res) .. ")"
  end
  local body = res.stdout or ""
  if res:ok() then
    return body
  end
  if body ~= "" and body:sub(-1) ~= "\n" then
    body = body .. "\n"
  end
  return body .. "(failed: " .. (((res.stderr or "") ~= "" and res.stderr) or "exit " .. tostring(res.code)) .. ")"
end

--- Whether a kind cluster of this name already exists — for attaching to a cluster someone else
--- stood up rather than provisioning one.
--- @param name string
--- @return boolean
function kind.exists(name)
  local res = shell.run({ "kind", "get", "clusters" })
  if not res:ok() then
    return false
  end
  for line in (res.stdout or ""):gmatch("[^\r\n]+") do
    if line:gsub("%s", "") == name then
      return true
    end
  end
  return false
end

--- The names of every kind cluster currently on this machine.
--- @return string[]
function kind.clusters()
  local names = {}
  local res = shell.run({ "kind", "get", "clusters" })
  if not res:ok() then
    return names
  end
  for line in (res.stdout or ""):gmatch("[^\r\n]+") do
    local n = line:gsub("%s", "")
    -- kind prints this to stdout when there are none.
    if n ~= "" and n ~= "Nokindclustersfound." then
      names[#names + 1] = n
    end
  end
  return names
end

return kind
