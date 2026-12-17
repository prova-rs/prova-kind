-- Self-test for prova-kind. `require("kind")` resolves to THIS plugin — prova.toml declares it as a
-- path plugin at "." — so the suite proves the plugin exactly the way a consumer uses it.
--
-- Two tiers, deliberately:
--
--   * HERMETIC (no docker, no kind, no network) — the surface exists and is shaped right. This is
--     the bar the plugin must ALWAYS clear, on any machine, in any CI runner.
--   * LIVE (`requires = { "kind", "kubectl", "docker" }`) — a real cluster is created, driven, and
--     torn down. Skips cleanly where the tools are absent.
--
-- Creating a cluster is expensive (tens of seconds), so the live tier stands ONE cluster up at file
-- scope and every live proof shares it. That is what fixtures are for: `Scope.File` means one
-- create, one delete, no matter how many proofs use it.

local kind = require("kind")

-- Each proof names the claims in docs/design/contract.md it proves with `covers`, so `prova attest`
-- can check that every claim was proven and `prova specs backfill` that every proof is backed.
local C = "docs/design/contract.md#"
local function live(...)
  return { requires = { "kind", "kubectl", "docker" }, timeout = "600s", covers = { ... } }
end
local function with_helm(...)
  return { requires = { "kind", "kubectl", "docker", "helm" }, timeout = "600s", covers = { ... } }
end

--------------------------------------------------------------------------------------------------
-- Hermetic — the contract, with nothing running
--------------------------------------------------------------------------------------------------

prova.test("exports the topology factory a consumer requires", { covers = { C .. "namespace" } }, function(t)
  t:expect(type(kind.cluster)):equals("function")
  t:expect(type(kind.exists)):equals("function")
  t:expect(type(kind.clusters)):equals("function")
end)

prova.test("greet is gone — the skeleton API is not part of the contract", { covers = { C .. "namespace" } }, function(t)
  t:expect(kind.greet):is_nil()
end)

prova.test("a diagnose section that fails keeps what it read and says why after it", { covers = { C .. "diagnose" } }, function(t)
  local function result(code, stdout, stderr)
    return { stdout = stdout, stderr = stderr, code = code, ok = function(r) return r.code == 0 end }
  end
  t:expect(kind.diagnose_body(true, result(0, "all good\n", ""))):equals("all good\n")
  t:expect(kind.diagnose_body(true, result(1, "[pod/a/crash] attempt-2", "error: previous terminated container \"sidecar\" not found\n")))
    :equals("[pod/a/crash] attempt-2\n(failed: error: previous terminated container \"sidecar\" not found\n)")
  t:expect(kind.diagnose_body(true, result(2, "", ""))):equals("(failed: exit 2)")
  t:expect(kind.diagnose_body(false, "kubectl not found")):equals("(could not run: kubectl not found)")
end)

-- A child suite on stub `kind` and `kubectl`: a test that fails with a cluster in scope.
local function failing_child(t, opts_lua)
  local dir = t:tempdir("child")
  local bin = dir .. "/bin"
  fs.mkdir(bin)
  fs.write(bin .. "/kind", "#!/bin/sh\nexit 0\n")
  fs.write(bin .. "/kubectl", "#!/bin/sh\necho \"stub kubectl $*\"\n")
  shell.run({ "chmod", "+x", bin .. "/kind", bin .. "/kubectl" })
  fs.write(dir .. "/prova.toml", string.format(
    '[run]\nproofs = ["proofs"]\n\n[dependencies]\nkind = { path = %q }\n', prova.root))
  fs.mkdir(dir .. "/proofs")
  fs.write(dir .. "/proofs/c_test.lua", string.format([[
local kind = require("kind")
prova.test("fails", {}, function(t)
  kind.cluster(t, %s)
  error("boom")
end)
]], opts_lua))
  local path = bin .. ":" .. (os.getenv("PATH") or "")
  return shell.run({ prova.bin, "--format", "json" }, { cwd = dir, env = { PATH = path }, check = false })
end

local function attachments(r)
  local found = {}
  for line in (r.stdout or ""):gmatch("[^\n]+") do
    local ok, ev = pcall(json.decode, line)
    if ok and type(ev) == "table" and ev.type == "attachment" then found[#found + 1] = ev end
  end
  return found
end

prova.test("a failing test in the cluster's scope gets its diagnosis attached", { covers = { C .. "diagnose-on-failure" } }, function(t)
  local r = failing_child(t, '{ name = "stub", diagnose = { resources = { "deployments" } } }')
  t:expect(r.code, r.stdout .. (r.stderr or "")):equals(1)
  local found = attachments(r)
  t:expect(#found, r.stdout):equals(1)
  t:expect(found[1].name):equals("kind-stub-diagnose.txt")
  local text = fs.read(found[1].file)
  t:expect(text):contains("== kubectl get nodes -o wide")
  t:expect(text, "its options reach diagnose"):contains("== kubectl get deployments -A -o wide")
  t:expect(text, "through the stub, pinned to this cluster"):contains("stub kubectl --kubeconfig")
end)

prova.test("diagnose = false attaches nothing", { covers = { C .. "diagnose-on-failure" } }, function(t)
  local r = failing_child(t, '{ name = "stub", diagnose = false }')
  t:expect(r.code, r.stdout .. (r.stderr or "")):equals(1)
  t:expect(#attachments(r), r.stdout):equals(0)
end)

prova.test("exists() is false for a name no cluster could have", { covers = { C .. "exists" } }, function(t)
  -- Also the hermetic proof that `exists` tolerates `kind` being absent: with no kind on PATH the
  -- shell.run fails and the answer is a plain false, never a raise.
  t:expect(kind.exists("prova-kind-no-such-cluster-9d4f1a")):is_falsy()
end)

prova.test("clusters() returns a list, never nil", { covers = { C .. "clusters" } }, function(t)
  local names = kind.clusters()
  t:expect(type(names)):equals("table")
  -- kind prints "No kind clusters found." to stdout when empty; that must not surface as a name.
  for _, n in ipairs(names) do
    t:expect(n):never():contains("No kind clusters")
  end
end)

--------------------------------------------------------------------------------------------------
-- Live — a real control plane
--------------------------------------------------------------------------------------------------


-- One cluster for the whole file. `Scope.File` ties its teardown to the file, so the delete happens
-- once, after the last proof below.
local cluster = prova.fixture("cluster", Scope.File, function(ctx)
  return kind.cluster(ctx)
end)

prova.test("creates a cluster whose API server answers", live(C .. "creates-a-cluster", C .. "cluster-names"), function(t)
  local c = t:use(cluster)

  t:expect(c.name):contains("prova-kind")
  t:expect(c.context):equals("kind-" .. c.name)
  t:expect(c.kubeconfig):is_file()

  -- The real proof that this is a live control plane: it can serve its own version.
  local out = c:kubectl({ "version", "-o", "json" })
  t:expect(out):contains("serverVersion")
end)

prova.test("the new cluster reports itself to `kind get clusters`", live(C .. "exists", C .. "clusters"), function(t)
  local c = t:use(cluster)
  t:expect(kind.exists(c.name)):is_true()
  t:expect(kind.clusters()):contains(c.name)
end)

prova.test("kubeconfig is pinned — never the ambient context", live(C .. "pinned-context"), function(t)
  local c = t:use(cluster)
  -- An ambient KUBECONFIG pointing at a file that doesn't exist: a call that used it would fail.
  -- Every call below still reaches this cluster, so none of them read the ambient config.
  local ambient = t:tempdir() .. "/ambient-kubeconfig"
  fs.write(ambient, "apiVersion: v1\nkind: Config\ncurrent-context: elsewhere\ncontexts: []\nclusters: []\nusers: []\n")
  local res = c:try_kubectl({ "get", "ns", "default", "-o", "name" }, { env = { KUBECONFIG = ambient } })
  t:expect(res:ok(), "kubectl reached this cluster despite an ambient KUBECONFIG"):is_true()
  t:expect(res.stdout):contains("namespace/default")

  -- A decoy made current inside the cluster's own kubeconfig, pointing at a dead server. A call that
  -- followed current-context would fail; a call that names the context still reaches the cluster.
  -- `kubectl config` edits the file named by --kubeconfig, which is the cluster's own.
  c:kubectl({ "config", "set-cluster", "decoy", "--server=https://127.0.0.1:1" })
  c:kubectl({ "config", "set-context", "decoy", "--cluster=decoy", "--user=decoy" })
  c:kubectl({ "config", "use-context", "decoy" })
  t:defer(function()
    shell.run({ "kubectl", "--kubeconfig", c.kubeconfig, "config", "use-context", c.context })
  end)
  t:expect(c:kubectl({ "get", "ns", "default", "-o", "name" }), "the pinned context wins over current-context")
    :contains("namespace/default")
  shell.run({ "kubectl", "--kubeconfig", c.kubeconfig, "config", "use-context", c.context })
  -- current-context inside OUR kubeconfig is this cluster and nothing else. This is the guard
  -- against a proof retargeting a developer's real cluster.
  local ctxs = c:kubectl({ "config", "current-context" })
  t:expect((ctxs:gsub("%s", ""))):equals(c.context)
end)

prova.test("applies a manifest and waits on a real condition", live(C .. "apply-and-wait", C .. "kubectl"), function(t)
  local c = t:use(cluster)

  -- A Deployment is the smallest thing that exercises apply + wait + logs together. `pause` is the
  -- image kind already has on its nodes, so this needs no pull.
  c:apply([[
apiVersion: apps/v1
kind: Deployment
metadata:
  name: prova-probe
  labels: { app: prova-probe }
spec:
  replicas: 1
  selector:
    matchLabels: { app: prova-probe }
  template:
    metadata:
      labels: { app: prova-probe }
    spec:
      containers:
        - name: pause
          image: registry.k8s.io/pause:3.10
]])

  c:wait("condition=Available", "deploy/prova-probe", { timeout = "180s" })

  -- A target with a selector is split into kubectl's argv.
  c:wait("condition=Ready", "pod -l app=prova-probe", { timeout = "180s" })

  local pods = c:kubectl({ "get", "pods", "-l", "app=prova-probe", "-o", "name" })
  t:expect(pods):contains("pod/prova-probe")
end)

prova.test("try_kubectl reports failure instead of raising; kubectl raises with stderr", live(C .. "try-kubectl", C .. "kubectl"), function(t)
  local c = t:use(cluster)
  local ok, err = pcall(function() return c:kubectl({ "get", "deploy/definitely-not-here" }) end)
  t:expect(ok, "kubectl raises on a failed call"):is_false()
  t:expect(tostring(err), "the error carries kubectl's stderr"):contains("not found")
  local res = c:try_kubectl({ "get", "deploy/definitely-not-here" })
  t:expect(res:ok()):is_falsy()
  t:expect(res.stderr):contains("not found")
end)

prova.test("logs() never raises, even for a target that does not exist", live(C .. "logs-never-raise"), function(t)
  local c = t:use(cluster)
  -- Diagnostics must not mask the failure being diagnosed.
  t:expect(c:logs("deploy/definitely-not-here")):equals("")
end)

-- A pod whose `crash` container counts its runs in an emptyDir (which outlives a container
-- restart) and exits, so `--previous` has a run to read, beside a `sidecar` that only says hello.
local CRASHER = [[
apiVersion: v1
kind: Pod
metadata:
  name: prova-crasher
  labels: { app: prova-crasher }
spec:
  volumes: [ { name: d, emptyDir: {} } ]
  containers:
    - name: crash
      image: busybox:1.36
      command: ["sh", "-c", "n=$(cat /d/n 2>/dev/null || echo 0); n=$((n+1)); echo $n > /d/n; echo attempt-$n; sleep 2; exit 1"]
      volumeMounts: [ { name: d, mountPath: /d } ]
    - name: sidecar
      image: busybox:1.36
      command: ["sh", "-c", "echo sidecar-says-hello; sleep 3600"]
]]

prova.test("logs reads a crashed container's previous run, and one container by name", live(C .. "logs-previous-and-container"), function(t)
  local c = t:use(cluster)
  c:apply(CRASHER)
  prova.retry(function()
    local n = c:try_kubectl({ "get", "pod", "prova-crasher", "-o",
      "jsonpath={.status.containerStatuses[?(@.name=='crash')].restartCount}" }).stdout
    return tonumber(n) and tonumber(n) >= 1
  end, { timeout = "180s", message = "the crash container never restarted" })
  -- Read while a run is going: then the previous run is exactly one attempt before the current.
  -- A restart can land between the two reads, so retry until a pair agrees.
  prova.retry(function()
    local now = c:logs("pod/prova-crasher", { container = "crash" }):match("attempt%-(%d+)")
    local before = c:logs("pod/prova-crasher", { container = "crash", previous = true }):match("attempt%-(%d+)")
    return now ~= nil and before ~= nil and tonumber(before) == tonumber(now) - 1
  end, { timeout = "90s", message = "previous never read the run before the current one" })
  t:expect(c:logs("pod/prova-crasher", { container = "sidecar" }), "one container by name")
    :contains("sidecar-says-hello")
end)

prova.test("nodes names the cluster's node containers, and node_exec runs on one, stdin fed", live(C .. "nodes", C .. "node-exec"), function(t)
  local c = t:use(cluster)
  local nodes = c:nodes()
  t:expect(nodes):equals({ c.name .. "-control-plane" })
  t:expect(c:node_exec(nodes[1], { "cat", "/etc/hostname" })):contains(nodes[1])
  t:expect(c:node_exec(nodes[1], { "sh", "-c", "cat > /tmp/prova-in && cat /tmp/prova-in" }, { stdin = "through stdin" }))
    :equals("through stdin")
  local ok, err = pcall(function() return c:node_exec(nodes[1], { "sh", "-c", "echo boom >&2; exit 3" }) end)
  t:expect(ok, "a failed command raises"):is_false()
  t:expect(tostring(err), "with its stderr"):contains("boom")
  t:expect(c:try_node_exec(nodes[1], { "false" }):ok(), "try_ hands back the result"):is_falsy()
end)

prova.test("node_exec refuses, by name, a container that isn't one of the cluster's nodes", live(C .. "node-exec"), function(t)
  local c = t:use(cluster)
  local marker = "/tmp/prova-kind-refused-" .. tostring(os.time())
  for _, bad in ipairs({ "not-a-node", c.name .. "-worker" }) do
    local ok, err = pcall(function() return c:try_node_exec(bad, { "touch", marker }) end)
    t:expect(ok, bad):is_false()
    t:expect(tostring(err)):contains(string.format("%q is not one of cluster %s's nodes", bad, c.name))
  end
  -- Refused before anything ran: the marker is on no node, and not on the host either.
  t:expect(c:try_node_exec(c:nodes()[1], { "test", "-e", marker }):ok(), "nothing ran on a node"):is_falsy()
  t:expect(fs.exists(marker), "nothing ran on the host"):equals(false)
end)

--- The crasher pod with its containers in the given order, under its own name.
local function crasher(name, sidecar_first)
  local crash = [[
    - name: crash
      image: busybox:1.36
      command: ["sh", "-c", "n=$(cat /d/n 2>/dev/null || echo 0); n=$((n+1)); echo $n > /d/n; echo attempt-$n; sleep 2; exit 1"]
      volumeMounts: [ { name: d, mountPath: /d } ]
]]
  local sidecar = [[
    - name: sidecar
      image: busybox:1.36
      command: ["sh", "-c", "echo sidecar-says-hello; sleep 3600"]
]]
  return "apiVersion: v1\nkind: Pod\nmetadata:\n  name: " .. name .. "\nspec:\n  volumes: [ { name: d, emptyDir: {} } ]\n  containers:\n"
    .. (sidecar_first and (sidecar .. crash) or (crash .. sidecar))
end

local function restarted(c, pod)
  prova.retry(function()
    local n = c:try_kubectl({ "get", "pod", pod, "-o",
      "jsonpath={.status.containerStatuses[?(@.name=='crash')].restartCount}" }).stdout
    return tonumber(n) and tonumber(n) >= 1
  end, { timeout = "180s", message = pod .. "'s crash container never restarted" })
end

--- The body of the section `diagnose` headed with exactly `head`.
local function section_of(text, head)
  local at = text:find("== kubectl " .. head .. "\n", 1, true)
  if not at then return nil end
  local body = text:sub(at + #("== kubectl " .. head .. "\n"))
  local next_head = body:find("\n== kubectl ", 1, true)
  return next_head and body:sub(1, next_head - 1) or body
end

prova.test("diagnose gathers nodes, pods, events, named kinds and workload logs, and never raises", live(C .. "diagnose"), function(t)
  local c = t:use(cluster)
  c:apply(crasher("prova-diag-a", false))
  restarted(c, "prova-diag-a")
  local text = c:diagnose{ resources = { "deployments", "nosuchkinds" }, workloads = { "pod/prova-diag-a", "deploy/not-here" }, tail = 5 }
  t:expect(text):contains("== kubectl get nodes -o wide")
  t:expect(text, "the node itself"):contains(c.name .. "-control-plane")
  t:expect(text):contains("== kubectl get pods -A -o wide")
  t:expect(text, "a pod by name"):contains("prova-diag-a")
  t:expect(text, "events read, sorted by when they were made"):contains("== kubectl get events -A --sort-by=.metadata.creationTimestamp\n")
  t:expect(section_of(text, "get events -A --sort-by=.metadata.creationTimestamp"), "and not failed"):never():contains("(failed:")
  t:expect(text):contains("== kubectl get deployments -A -o wide")
  t:expect(text, "a kind that can't be read says why"):matches("== kubectl get nosuchkinds %-A %-o wide\n%(failed: [^\n]+")
  local L = "logs pod/prova-diag-a --all-containers --prefix --ignore-errors --tail=5"
  t:expect(section_of(text, L), "each line says its pod and container"):contains("[pod/prova-diag-a/sidecar] sidecar-says-hello")
  t:expect(section_of(text, L .. " --previous"), "the crashed run, beside a sidecar that has none"):contains("[pod/prova-diag-a/crash] attempt-")
  t:expect(text, "a workload that isn't there says so"):matches("== kubectl logs deploy/not%-here[^\n]*\n%(failed:")
end)

prova.test("diagnose keeps a crashed run's previous logs with the sidecar listed first", live(C .. "diagnose"), function(t)
  local c = t:use(cluster)
  c:apply(crasher("prova-diag-b", true))
  restarted(c, "prova-diag-b")
  local text = c:diagnose{ workloads = { "pod/prova-diag-b" }, tail = 5 }
  local prev = section_of(text, "logs pod/prova-diag-b --all-containers --prefix --ignore-errors --tail=5 --previous")
  t:expect(prev, text):contains("[pod/prova-diag-b/crash] attempt-")
end)

prova.test("diagnose has one bound for the whole call, and a section it didn't reach says so", live(C .. "diagnose"), function(t)
  local c = t:use(cluster)
  local text = c:diagnose{ workloads = { "pod/prova-diag-a" }, timeout = "0s" }
  t:expect(text):contains("== kubectl get nodes -o wide\n(not reached: diagnose's 0s bound ran out)")
  t:expect(text, "every section"):never():contains("control-plane")
  local ok, err = pcall(function() return c:diagnose{ timeout = "soon" } end)
  t:expect(ok):is_false()
  t:expect(tostring(err)):contains("diagnose: timeout soon is not a duration")
end)

prova.test("port_forward tunnels to a workload and real HTTP comes back", live(C .. "port-forward"), function(t)
  local c = t:use(cluster)

  -- CoreDNS is in every kind cluster and serves Prometheus metrics on 9153 over plain HTTP, so this
  -- proves the tunnel end to end with no image to pull and nothing to deploy. It also exercises the
  -- `namespace` option, which a workload in `default` never would.
  local url = c:port_forward("deploy/coredns", 9153, { namespace = "kube-system" })
  t:expect(url):matches("^http://127%.0%.0%.1:%d+$")

  local res = http.get(url .. "/metrics")
  t:expect(res.status):equals(200)
  t:expect(res.body):contains("coredns_")
end)

prova.test("load_image makes a host-built image resolvable on the nodes", live(C .. "load-image"), function(t)
  local c = t:use(cluster)

  -- Build a tiny image from scratch so this needs no registry: FROM the pause image kind already
  -- has, retagged locally. `docker.build` needs a context, so give it a temp one.
  local dir = fs.tempdir()
  t:defer(function()
    fs.remove_all(dir)
  end)
  fs.write(dir .. "/Dockerfile", "FROM registry.k8s.io/pause:3.10\n")
  local ref = docker.build{ context = dir, tag = "prova-kind-load-probe:test" }

  c:load_image(ref)

  -- The node's containerd now lists it — the assertion that ImagePullBackOff cannot happen.
  local out = shell.run({
    "docker", "exec", c.name .. "-control-plane",
    "crictl", "images", "-o", "json",
  })
  t:expect(out.stdout):contains("prova-kind-load-probe")
end)

-- `:helm` pins the cluster's kubeconfig and context the same way `:kubectl` does, so "the chart
-- installs and uninstalls cleanly against a real API server" is a few lines. The chart is a single
-- ConfigMap written here: no registry, no image pull, nothing but the API server under test.

prova.test("helm installs and uninstalls a chart against this cluster", with_helm(C .. "helm", C .. "pinned-context"), function(t)
  local c = t:use(cluster)
  local chart = t:tempdir() .. "/probe"
  fs.mkdir(chart .. "/templates")
  fs.write(chart .. "/Chart.yaml", "apiVersion: v2\nname: probe\nversion: 0.1.0\n")
  fs.write(chart .. "/templates/cm.yaml", [[
apiVersion: v1
kind: ConfigMap
metadata:
  name: {{ .Release.Name }}-probe
data:
  greeting: {{ .Values.greeting | default "hello" | quote }}
]])

  c:helm({ "install", "helm-probe", chart, "--set", "greeting=from-helm", "--wait" })
  t:expect(c:helm({ "list", "-q" })):contains("helm-probe")
  t:expect(c:kubectl({ "get", "configmap", "helm-probe-probe", "-o", "jsonpath={.data.greeting}" }))
    :equals("from-helm")

  c:helm({ "uninstall", "helm-probe", "--wait" })
  local gone = c:try_kubectl({ "get", "configmap", "helm-probe-probe" })
  t:expect(gone:ok(), "the release's objects are removed on uninstall"):equals(false)
end)

prova.test("try_helm reports failure instead of raising", with_helm(C .. "helm"), function(t)
  local c = t:use(cluster)
  local res = c:try_helm({ "status", "no-such-release" })
  t:expect(res:ok()):equals(false)
  t:expect(res.stderr):contains("not found")
end)

--------------------------------------------------------------------------------------------------
-- Teardown — with a context we can run by hand
--------------------------------------------------------------------------------------------------

-- A stand-in for a fixture context: it records what the package defers, so the proof can run the
-- teardown itself and then look at the machine. A real scope ending does exactly this.
local function recording_ctx()
  local deferred = {}
  return {
    deferred = deferred,
    defer = function(_, fn) deferred[#deferred + 1] = fn end,
    manage = function(_, x) return x end,
    -- No test fails in this stand-in's scope, so a failure handler is kept and never called.
    on_failure = function() end,
  }, function()
    for i = #deferred, 1, -1 do deferred[i]() end
  end
end

prova.test("opts.name names the cluster, and teardown deletes it", live(C .. "cluster-names", C .. "teardown"), function(t)
  local name = "prova-kind-named-" .. tostring(os.time())
  local ctx, run_teardown = recording_ctx()
  -- If this proof fails before its own teardown runs, still clean up the cluster it made.
  t:defer(function() shell.run({ "kind", "delete", "cluster", "--name", name }) end)

  local c = kind.cluster(ctx, { name = name })
  t:expect(c.name):equals(name)
  t:expect(c.context):equals("kind-" .. name)
  t:expect(kind.exists(name), "the named cluster exists while its scope is open"):is_true()

  run_teardown()
  t:expect(kind.exists(name), "teardown deleted the cluster"):is_false()
end)

prova.test("a create that fails part-way still has its teardown registered", live(C .. "teardown"), function(t)
  local name = "prova-kind-doomed-" .. tostring(os.time())
  local ctx, run_teardown = recording_ctx()
  t:defer(function() shell.run({ "kind", "delete", "cluster", "--name", name }) end)

  -- A config file that isn't a kind config: `kind create` refuses it.
  local config = t:tempdir() .. "/not-a-kind-config.yaml"
  fs.write(config, "this: is not a kind Cluster\n")
  local ok = pcall(kind.cluster, ctx, { name = name, config = config })
  t:expect(ok, "the create failed"):is_false()
  t:expect(#ctx.deferred, "the deletion was registered before the create ran"):equals(1)

  run_teardown()
  t:expect(kind.exists(name)):is_false()
end)

prova.test("teardown deletes through the cluster's own kubeconfig, and a failed delete raises", live(C .. "teardown"), function(t)
  local name = "prova-kind-locked-" .. tostring(os.time())
  local ctx, run_teardown = recording_ctx()
  local c = kind.cluster(ctx, { name = name })
  local dir = c.kubeconfig:match("^(.*)/[^/]+$")
  -- Clean up through the cluster's own kubeconfig, once it is writable again: a delete through the
  -- user's takes ~/.kube/config's lock and can lose to another teardown, leaving the cluster behind
  -- with nothing said. A failed cleanup raises, as the package's own teardown does.
  t:defer(function()
    shell.run({ "chmod", "755", dir })
    local res = shell.run({ "kind", "delete", "cluster", "--name", name, "--kubeconfig", c.kubeconfig })
    assert(res:ok(), "cleanup: kind delete cluster " .. name .. " failed; it may be left behind:\n" .. (res.stderr or ""))
  end)

  -- Make the cluster's own kubeconfig unlockable. A delete through it fails; a delete through the
  -- user's kubeconfig would succeed, so the raise below also proves which kubeconfig was used.
  t:expect(shell.run({ "chmod", "555", dir }):ok()):is_true()
  local ok, err = pcall(run_teardown)
  t:expect(ok, "a failed delete raises"):is_false()
  t:expect(tostring(err)):contains("kind delete cluster " .. name .. " failed")
end)
