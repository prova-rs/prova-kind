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

--------------------------------------------------------------------------------------------------
-- Hermetic — the contract, with nothing running
--------------------------------------------------------------------------------------------------

prova.test("exports the topology factory a consumer requires", function(t)
  t:expect(type(kind.cluster)):equals("function")
  t:expect(type(kind.exists)):equals("function")
  t:expect(type(kind.clusters)):equals("function")
end)

prova.test("greet is gone — the skeleton API is not part of the contract", function(t)
  t:expect(kind.greet):is_nil()
end)

prova.test("exists() is false for a name no cluster could have", function(t)
  -- Also the hermetic proof that `exists` tolerates `kind` being absent: with no kind on PATH the
  -- shell.run fails and the answer is a plain false, never a raise.
  t:expect(kind.exists("prova-kind-no-such-cluster-9d4f1a")):is_falsy()
end)

prova.test("clusters() returns a list, never nil", function(t)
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

local LIVE = { requires = { "kind", "kubectl", "docker" }, timeout = "600s" }

-- One cluster for the whole file. `Scope.File` ties its teardown to the file, so the delete happens
-- once, after the last proof below.
local cluster = prova.fixture("cluster", Scope.File, function(ctx)
  return kind.cluster(ctx)
end)

prova.test("creates a cluster whose API server answers", LIVE, function(t)
  local c = t:use(cluster)

  t:expect(c.name):contains("prova-kind")
  t:expect(c.context):equals("kind-" .. c.name)
  t:expect(c.kubeconfig):is_file()

  -- The real proof that this is a live control plane: it can serve its own version.
  local out = c:kubectl({ "version", "-o", "json" })
  t:expect(out):contains("serverVersion")
end)

prova.test("the new cluster reports itself to `kind get clusters`", LIVE, function(t)
  local c = t:use(cluster)
  t:expect(kind.exists(c.name)):is_true()
  t:expect(kind.clusters()):contains(c.name)
end)

prova.test("kubeconfig is pinned — never the ambient context", LIVE, function(t)
  local c = t:use(cluster)
  -- current-context inside OUR kubeconfig is this cluster and nothing else. This is the guard
  -- against a proof retargeting a developer's real cluster.
  local ctxs = c:kubectl({ "config", "current-context" })
  t:expect(ctxs:gsub("%s", "")):equals(c.context)
end)

prova.test("applies a manifest and waits on a real condition", LIVE, function(t)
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

  local pods = c:kubectl({ "get", "pods", "-l", "app=prova-probe", "-o", "name" })
  t:expect(pods):contains("pod/prova-probe")
end)

prova.test("try_kubectl reports failure instead of raising", LIVE, function(t)
  local c = t:use(cluster)
  local res = c:try_kubectl({ "get", "deploy/definitely-not-here" })
  t:expect(res:ok()):is_falsy()
  t:expect(res.stderr):contains("not found")
end)

prova.test("logs() never raises, even for a target that does not exist", LIVE, function(t)
  local c = t:use(cluster)
  -- Diagnostics must not mask the failure being diagnosed.
  t:expect(c:logs("deploy/definitely-not-here")):equals("")
end)

prova.test("port_forward tunnels to a workload and real HTTP comes back", LIVE, function(t)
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

prova.test("load_image makes a host-built image resolvable on the nodes", LIVE, function(t)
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
local HELM = { requires = { "kind", "kubectl", "docker", "helm" }, timeout = "600s" }

prova.test("helm installs and uninstalls a chart against this cluster", HELM, function(t)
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

prova.test("try_helm reports failure instead of raising", HELM, function(t)
  local c = t:use(cluster)
  local res = c:try_helm({ "status", "no-such-release" })
  t:expect(res:ok()):equals(false)
  t:expect(res.stderr):contains("not found")
end)
