# prova-kind v1 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Implement the `kind` plugin — a Prova topology that provisions a disposable Kubernetes-in-Docker cluster and hands back a kubeconfig plus a small driveable handle.

**Architecture:** One namespace table (`init.lua`) with a single factory, `kind.cluster(ctx, opts)`, that shells out to the `kind` CLI via `shell.run` argv tables. Teardown registers before creation. The cluster name and kubeconfig both derive from `ctx:tempdir()`, so provisioning is unique under `--jobs` and never touches `~/.kube/config`. The plugin is advertised as a topology in `prova.toml`, so `prova up`, `prova start`, and MCP warm mode all work over one definition.

**Tech Stack:** Lua (Prova plugin), the `kind` CLI (v0.31.0 local), Docker, GitHub Actions.

**Spec:** `docs/design/2026-07-23-prova-kind-design.md`

## Global Constraints

- Prova version floor stays `prova = ">=0.3"` in `prova.toml` — do not raise it.
- The plugin owns **cluster lifecycle only**. No `kubectl`, no manifest application, no port-forwarding — those belong to `prova-kubernetes`.
- Never read or write `~/.kube/config`. Always pass `--kubeconfig <tempdir>/kubeconfig`.
- Teardown must delete only its own cluster by name. Never enumerate or reap other clusters.
- Never use `os.time()` for uniqueness — 1-second resolution collides under `--jobs`.
- All shell calls use **argv tables** (`{"kind", "create", ...}`), never shell strings — no quoting bugs.
- Real-cluster tests are gated `requires = { "kind", "docker" }` so they skip cleanly where the tools are absent.
- Every task ends green: `prova` passes and `prova plugin lint init.lua` is clean.

## File Structure

| File | Responsibility |
|---|---|
| `prova.toml` | Package manifest + `[[plugin.topologies]]` advertisement |
| `init.lua` | The whole implementation: option validation, provisioning, handle methods |
| `library/kind.lua` | LuaCATS `---@meta` stub — what makes the API answerable to editors and `introspect` |
| `proofs/kind_test.lua` | Hermetic proofs + gated real-cluster proofs |
| `.github/workflows/test.yaml` | Installs `kind` so the gated proofs actually run in CI |

---

### Task 1: Advertise the topology and validate options

Delivers the hermetic core: the plugin loads, advertises a `cluster` topology, and refuses ambiguous options before touching the shell.

**Files:**
- Modify: `prova.toml`
- Modify: `init.lua` (replace the generated `greet` stub)
- Test: `proofs/kind_test.lua` (replace the generated stub test)

**Interfaces:**
- Consumes: nothing (first task)
- Produces: `kind.cluster(ctx, opts?)` — raises on invalid opts. Later tasks fill in provisioning. Internal helper `node_image(opts) -> string|nil`.

- [ ] **Step 1: Write the failing tests**

Replace the entire contents of `proofs/kind_test.lua`:

```lua
-- Self-test for prova-kind. `require("kind")` resolves to THIS plugin — prova.toml declares it as a
-- path plugin at "." — so the suite proves the plugin exactly the way a consumer uses it.
--
-- The option-validation proofs are hermetic: they never reach the shell, so they run everywhere.
-- Real provisioning is gated on `requires = { "kind", "docker" }` and skips cleanly without them.
local kind = require("kind")

prova.test("exposes its cluster factory", function(t)
  t:expect(type(kind.cluster)):equals("function")
end)

prova.test("refuses image and k8s_version together", function(t)
  -- Ambiguous: two ways to name the node image. Raise rather than silently pick one.
  -- Hermetic — this must fail before any shell call.
  local ok, err = pcall(kind.cluster, t, {
    image = "kindest/node:v1.31.0",
    k8s_version = "1.31.0",
  })
  t:expect(ok):equals(false)
  t:expect(tostring(err)):contains("mutually exclusive")
end)
```

- [ ] **Step 2: Run the tests to verify they fail**

Run: `cd ~/prova-rs/prova-kind && prova`

Expected: FAIL. `exposes its cluster factory` fails because `kind.cluster` is `nil` (the scaffold only has `greet`), so `type(nil)` is `"nil"`, not `"function"`.

- [ ] **Step 3: Implement option validation**

Replace the entire contents of `init.lua`:

```lua
-- prova-kind — provision a disposable Kubernetes-in-Docker cluster as a Prova topology.
--
-- SCOPE: this plugin owns the CLUSTER LIFECYCLE and nothing else. Applying manifests, querying
-- resources, waiting for rollouts, and port-forwarding belong to prova-kubernetes, which takes any
-- kubeconfig and so works against kind, EKS, or a shared dev cluster alike.
--
--   local kind = require("kind")
--   local cluster = kind.cluster(ctx, { k8s_version = "1.31.0" })
--   cluster:load_image("my-api:test")   -- registry-free image load
--   -- hand cluster.kubeconfig to prova-kubernetes to drive it

local kind = {}

local DEFAULT_TIMEOUT = "120s"

-- Resolve the node image. `image` is the full image reference; `k8s_version` is sugar for the
-- kindest/node tag. Both together is ambiguous, so it raises rather than silently picking one.
local function node_image(opts)
  if opts.image and opts.k8s_version then
    error("kind.cluster: opts.image and opts.k8s_version are mutually exclusive")
  end
  if opts.image then
    return opts.image
  end
  if opts.k8s_version then
    -- Normalize a leading "v" so "1.31.0" and "v1.31.0" both yield kindest/node:v1.31.0.
    local version = (tostring(opts.k8s_version):gsub("^v", ""))
    return "kindest/node:v" .. version
  end
  return nil
end

--- Provision a disposable kind cluster and return a driveable handle. Teardown is tied to `ctx`.
--- @param ctx   the topology/test context (for `:tempdir` / `:defer`)
--- @param opts  { name?: string, image?: string, k8s_version?: string, timeout?: string }
function kind.cluster(ctx, opts)
  opts = opts or {}
  -- Validate FIRST: hermetic, before any shell call or temp directory.
  local image = node_image(opts)

  error("kind.cluster: provisioning not implemented yet")
end

return kind
```

- [ ] **Step 4: Run the tests to verify they pass**

Run: `cd ~/prova-rs/prova-kind && prova`

Expected: PASS, 2 passed 0 failed. Both proofs are hermetic — no Docker, no kind binary needed.

- [ ] **Step 5: Advertise the topology**

In `prova.toml`, insert this block immediately after the `[plugin]` table and before `[requires]`:

```toml
# The public topology contract. A project references `cluster` in its [topologies]; the `factory` is
# this plugin's own detail. `requires` is the environment gate — without the kind binary or docker on
# PATH, `prova up` and any test using it skip cleanly instead of failing deep inside the factory.
[[plugin.topologies]]
name     = "cluster"
factory  = "cluster"
requires = ["kind", "docker"]
```

- [ ] **Step 6: Verify the suite still passes and the plugin lints**

Run: `cd ~/prova-rs/prova-kind && prova && prova plugin lint init.lua`

Expected: 2 passed, and lint reports no errors.

- [ ] **Step 7: Commit**

```bash
cd ~/prova-rs/prova-kind
git add prova.toml init.lua proofs/kind_test.lua
git commit -m "feat: advertise the cluster topology and validate options

Replaces the generated greet stub with the kind.cluster factory's option
handling. image and k8s_version are mutually exclusive, so passing both
raises before any shell call rather than silently picking one; a leading
v in k8s_version is normalized.

Provisioning is not implemented yet and raises explicitly."
```

---

### Task 2: Provision and tear down a real cluster

Delivers the core value: a real cluster stands up, is reachable from the runner, and is reaped on scope exit.

**Files:**
- Modify: `init.lua`
- Test: `proofs/kind_test.lua`

**Interfaces:**
- Consumes: `node_image(opts)` and the `kind.cluster(ctx, opts)` shell from Task 1.
- Produces: `kind.cluster(ctx, opts)` returning `{ name: string, kubeconfig: string, kubeconfig_content: string, context: string, api_url: string }`. Task 3 hangs `load_image` and `run` methods off this same table.

- [ ] **Step 1: Write the failing tests**

Append to `proofs/kind_test.lua`:

```lua
-- One cluster for the whole file: creation costs ~60s, so Scope.File pays it once rather than
-- per test. Every gated proof below shares this instance.
local cluster = prova.fixture("cluster", Scope.File, function(ctx)
  return kind.cluster(ctx)
end)

prova.group("kind", { requires = { "kind", "docker" } }, function(g)
  g:test("provisions a cluster the runner can reach", function(t)
    local c = t:use(cluster)
    t:expect(fs.exists(c.kubeconfig)):is_true()
    t:expect(c.api_url):matches("^https://127%.0%.0%.1:%d+")
    t:expect(c.context):equals("kind-" .. c.name)
    t:expect(shell.run({ "kind", "get", "clusters" }).stdout):contains(c.name)
  end)

  g:test("isolates its kubeconfig from the user's", function(t)
    local c = t:use(cluster)
    -- The kubeconfig lives in the scope's temp dir, never in $HOME.
    t:expect(c.kubeconfig):contains("prova-")
    local home = os.getenv("HOME")
    if home and fs.exists(home .. "/.kube/config") then
      -- The user's real clusters must be untouched by our provisioning.
      t:expect(fs.read(home .. "/.kube/config")):never():contains(c.name)
    end
  end)
end)
```

- [ ] **Step 2: Run the tests to verify they fail**

Run: `cd ~/prova-rs/prova-kind && prova`

Expected: FAIL with `kind.cluster: provisioning not implemented yet` (the explicit raise from Task 1). If `kind` or Docker is missing locally, these two SKIP instead — that is also correct, but then you cannot verify this task locally and must rely on CI (Task 5).

- [ ] **Step 3: Implement provisioning**

In `init.lua`, replace the body of `kind.cluster` — that is, replace this line:

```lua
  error("kind.cluster: provisioning not implemented yet")
```

with:

```lua
  -- ctx:tempdir() is unique per scope and removed with it. Its basename is
  -- "prova-<pid>-<nanos>-<counter>": valid RFC-1123, and collision-free under --jobs, unlike
  -- os.time() whose 1-second resolution collides. One unique thing names the cluster AND holds
  -- the kubeconfig.
  local dir = ctx:tempdir()
  local name = opts.name or dir:match("([^/]+)$")
  local kubeconfig = dir .. "/kubeconfig"

  -- Registered BEFORE create, so a cluster that dies mid-creation is still reaped. Deleting a
  -- nonexistent cluster exits 0, so this is safe to run unconditionally.
  ctx:defer(function()
    shell.run({ "kind", "delete", "cluster", "--name", name, "--kubeconfig", kubeconfig })
  end)

  local argv = {
    "kind", "create", "cluster",
    "--name", name,
    "--kubeconfig", kubeconfig,
    -- kind's own readiness signal: block until the control-plane node reports Ready. This is
    -- control-plane readiness, NOT workload readiness — consumers wanting "my deployment rolled
    -- out" use prova-kubernetes' wait facet.
    "--wait", opts.timeout or DEFAULT_TIMEOUT,
  }
  if image then
    argv[#argv + 1] = "--image"
    argv[#argv + 1] = image
  end

  local created = shell.run(argv)
  assert(
    created:ok(),
    "kind create cluster '" .. name .. "' failed:\n" .. (created.stderr or "")
  )

  local content = fs.read(kubeconfig)

  local cluster = {
    name = name,
    kubeconfig = kubeconfig,
    kubeconfig_content = content,
    context = "kind-" .. name,
    -- The runner vantage: kind writes a 127.0.0.1 server address for the host.
    api_url = content:match("server:%s*(%S+)"),
  }

  return cluster
```

- [ ] **Step 4: Run the tests to verify they pass**

Run: `cd ~/prova-rs/prova-kind && prova`

Expected: PASS, 4 passed 0 failed (2 hermetic + 2 gated). Takes ~60s for cluster creation.

- [ ] **Step 5: Verify no cluster leaked**

Run: `kind get clusters`

Expected: only clusters that existed before this run. No `prova-*` cluster remains — teardown reaped it.

- [ ] **Step 6: Commit**

```bash
cd ~/prova-rs/prova-kind
git add init.lua proofs/kind_test.lua
git commit -m "feat: provision and tear down a real kind cluster

kind.cluster now creates a cluster and returns a handle carrying its
name, kubeconfig path and content, kubectl context, and the runner-facing
API URL.

Teardown registers before creation so a cluster that dies mid-create is
still reaped. The cluster name and kubeconfig both derive from
ctx:tempdir(), which is unique per scope, so provisioning is safe under
--jobs and never touches ~/.kube/config."
```

---

### Task 3: Registry-free image loading and a raw-kind escape hatch

Delivers what makes black-box testing your own service hermetic: getting a locally-built image into the cluster with no registry.

**Files:**
- Modify: `init.lua`
- Test: `proofs/kind_test.lua`

**Interfaces:**
- Consumes: the cluster handle from Task 2.
- Produces: `cluster:load_image(tag: string) -> cluster` (chainable) and `cluster:run(argv: string[]) -> string` (stdout).

- [ ] **Step 1: Write the failing test**

Append inside the existing `prova.group("kind", ...)` block in `proofs/kind_test.lua`, after the last `g:test`:

```lua
  g:test("loads a local image into the cluster without a registry", function(t)
    local c = t:use(cluster)
    -- A tiny, universally available image. Pull it first so it exists in the local docker daemon.
    assert(shell.run({ "docker", "pull", "busybox:latest" }):ok(), "docker pull busybox failed")

    c:load_image("busybox:latest")

    -- kind names the control-plane node container "<cluster>-control-plane". Ask the node's own
    -- container runtime what images it has — proof the image crossed the boundary.
    local images = shell.run({
      "docker", "exec", c.name .. "-control-plane", "crictl", "images",
    })
    t:expect(images.stdout):contains("busybox")
  end)

  g:test("run targets this cluster and returns stdout", function(t)
    local c = t:use(cluster)
    -- `kind get nodes --name <cluster>` — the --name is appended by run() itself.
    t:expect(c:run({ "get", "nodes" })):contains(c.name .. "-control-plane")
  end)
```

- [ ] **Step 2: Run the tests to verify they fail**

Run: `cd ~/prova-rs/prova-kind && prova`

Expected: FAIL with `attempt to call a nil value (method 'load_image')` — the methods do not exist yet.

- [ ] **Step 3: Implement the handle methods**

In `init.lua`, insert these two method definitions after the `local cluster = { ... }` table literal and before `return cluster`:

```lua
  --- Load a locally-built image into the cluster's nodes — no registry involved. This is what makes
  --- testing your own service hermetic: build -> load -> apply -> probe.
  --- @param tag string  an image reference present in the local docker daemon
  function cluster:load_image(tag)
    local r = shell.run({ "kind", "load", "docker-image", tag, "--name", self.name })
    assert(
      r:ok(),
      "kind load docker-image '" .. tag .. "' failed:\n" .. (r.stderr or "")
    )
    return self
  end

  --- Escape hatch: run a raw `kind` subcommand against THIS cluster. `--name` is appended by us, so
  --- a call can never accidentally target another cluster.
  --- @param subcommand string[]  e.g. { "get", "nodes" }
  --- @return string stdout
  function cluster:run(subcommand)
    local cmd = { "kind" }
    for _, a in ipairs(subcommand) do
      cmd[#cmd + 1] = a
    end
    cmd[#cmd + 1] = "--name"
    cmd[#cmd + 1] = self.name

    local r = shell.run(cmd)
    assert(
      r:ok(),
      "kind " .. table.concat(subcommand, " ") .. " failed:\n" .. (r.stderr or "")
    )
    return r.stdout
  end
```

- [ ] **Step 4: Run the tests to verify they pass**

Run: `cd ~/prova-rs/prova-kind && prova`

Expected: PASS, 6 passed 0 failed.

- [ ] **Step 5: Commit**

```bash
cd ~/prova-rs/prova-kind
git add init.lua proofs/kind_test.lua
git commit -m "feat: add load_image and a raw-kind escape hatch

load_image pushes a locally-built image into the cluster's nodes with no
registry, which is what lets a suite build, load, apply, and probe its own
service hermetically.

run() appends --name itself so a raw kind subcommand can never target a
cluster other than its own."
```

---

### Task 4: Ship the LuaCATS stub

Delivers editor completion and `introspect` support. Without this, consumers get no signatures and `prova plugin lint` warns.

**Files:**
- Modify: `library/kind.lua`

**Interfaces:**
- Consumes: the full public API from Tasks 1-3.
- Produces: nothing at runtime — the stub is editor-only.

- [ ] **Step 1: Write the stub**

Replace the entire contents of `library/kind.lua`:

```lua
---@meta kind
--- prova-kind — provision a disposable Kubernetes-in-Docker cluster as a Prova topology.
---
--- Editor-only type stub for `require("kind")`: it gives consumers completion and signatures and
--- ships nothing at runtime. Keep it in sync with init.lua's public API.
---
--- This plugin owns the CLUSTER LIFECYCLE only. Driving Kubernetes — applying manifests, querying
--- resources, waiting for rollouts, port-forwarding — belongs to prova-kubernetes, which accepts any
--- kubeconfig and therefore works against kind, EKS, or a shared dev cluster alike.

local kind = {}

--- Options for `kind.cluster`. `image` and `k8s_version` are mutually exclusive — passing both
--- raises before any shell call rather than silently picking one.
---@class kind.ClusterOpts
---@field name? string         # override the generated cluster name (default: derived from ctx:tempdir())
---@field image? string        # full node image, e.g. "kindest/node:v1.31.0"
---@field k8s_version? string  # sugar for the node image tag; a leading "v" is normalized ("1.31.0" and "v1.31.0" are equivalent)
---@field timeout? string      # how long to wait for the control plane (default "120s")

--- A provisioned kind cluster. Teardown is tied to the `ctx` that created it: the cluster is deleted
--- when that scope ends, and only ever by name, so other clusters are never touched.
---@class kind.Cluster
---@field name string                # the cluster's name, unique per scope
---@field kubeconfig string          # path to an isolated kubeconfig — hand this to prova-kubernetes
---@field kubeconfig_content string  # the same kubeconfig's raw bytes
---@field context string             # the kubectl context name ("kind-" .. name)
---@field api_url string             # API server as the TEST RUNNER dials it (https://127.0.0.1:<port>)
local Cluster = {}

--- Load a locally-built image into the cluster's nodes — no registry involved. This is what makes
--- testing your own service hermetic: build the image, load it, apply the manifest, probe it.
--- Raises if the tag is absent from the local docker daemon. Chainable.
---@param tag string
---@return kind.Cluster
function Cluster:load_image(tag) end

--- Run a raw `kind` subcommand against THIS cluster, returning its stdout. `--name` is appended
--- automatically, so a call can never accidentally target another cluster. Raises on a non-zero exit.
---@param subcommand string[]  # e.g. { "get", "nodes" }
---@return string stdout
function Cluster:run(subcommand) end

--- Provision a disposable kind cluster, wait for its control plane to report Ready, and return the
--- live handle. Teardown is tied to `ctx`.
---
--- Readiness here is CONTROL-PLANE readiness, not workload readiness — for "my deployment finished
--- rolling out", use prova-kubernetes' wait facet against `cluster.kubeconfig`.
---
--- Gate tests on `requires = { "kind", "docker" }` so they skip cleanly where the tools are absent.
---@param ctx any
---@param opts? kind.ClusterOpts
---@return kind.Cluster
function kind.cluster(ctx, opts) end

return kind
```

- [ ] **Step 2: Verify the suite passes and lint is clean**

Run: `cd ~/prova-rs/prova-kind && prova && prova plugin lint init.lua`

Expected: 6 passed, and lint reports no errors and no missing-stub warning.

- [ ] **Step 3: Verify introspect sees the API**

Run: `prova eval 'return prova.help("kind")'` from inside `~/prova-rs/prova-kind`

Expected: entries for `kind.cluster`, `Cluster:load_image`, and `Cluster:run` with their signatures.

- [ ] **Step 4: Commit**

```bash
cd ~/prova-rs/prova-kind
git add library/kind.lua
git commit -m "docs: ship the LuaCATS stub for the kind namespace

The stub is what makes the plugin answerable to editors and to
introspect. It documents the cluster handle's fields, the mutually
exclusive image and k8s_version options, and that readiness is
control-plane readiness rather than workload readiness."
```

---

### Task 5: Run the gated proofs in CI

Delivers the point of the whole suite: the real proofs actually execute on every push instead of silently skipping.

**Files:**
- Modify: `.github/workflows/test.yaml`

**Interfaces:**
- Consumes: the gated proofs from Tasks 2-3.
- Produces: nothing consumed by later tasks.

- [ ] **Step 1: Add the kind install step**

In `.github/workflows/test.yaml`, insert this step immediately after the `actions/checkout@v4` step and before the `prova-rs/run-action@v1` step:

```yaml
      # ubuntu-latest ships Docker but NOT kind, so without this every `requires = { "kind" }` proof
      # skips and the plugin's real behavior is never exercised in CI. Pinned to match the version
      # the plugin is developed against.
      - name: Install kind
        run: |
          curl -fsSLo ./kind https://kind.sigs.k8s.io/dl/v0.31.0/kind-linux-amd64
          chmod +x ./kind
          sudo mv ./kind /usr/local/bin/kind
          kind version
```

- [ ] **Step 2: Verify the workflow file parses**

Run: `cd ~/prova-rs/prova-kind && python3 -c "import yaml,sys; yaml.safe_load(open('.github/workflows/test.yaml')); print('valid')"`

Expected: `valid`

- [ ] **Step 3: Commit**

```bash
cd ~/prova-rs/prova-kind
git add .github/workflows/test.yaml
git commit -m "ci: install kind so the gated proofs actually run

ubuntu-latest provides Docker but not kind, so every requires-gated proof
was skipping in CI and the plugin's real behavior was never exercised
there. Pinned to v0.31.0 to match the version developed against."
```

- [ ] **Step 4: Push and confirm CI is green**

```bash
cd ~/prova-rs/prova-kind
git push -u origin design/kind-v1
gh run watch
```

Expected: the Test workflow passes with **6 passed, 0 skipped** — confirming the gated proofs ran rather than skipped. If they show as skipped, the `requires` gate is not seeing the installed binary; investigate before merging.

---

### Task 6: Update the README

Delivers accurate consumer-facing documentation, replacing the archetype's `greet` placeholder.

**Files:**
- Modify: `README.md`

**Interfaces:**
- Consumes: the full public API.
- Produces: nothing.

- [ ] **Step 1: Replace the "Use it" and "What to build" sections**

In `README.md`, replace everything between the `## Use it` heading and the `## Develop` heading with:

````markdown
Declare it in your project's `prova.toml`, pinned to a released tag:

```toml
[plugins]
kind = { git = "https://github.com/prova-rs/prova-kind", tag = "v1" }
```

Then use it as a fixture:

```lua
local kind = require("kind")

local cluster = prova.fixture("cluster", Scope.File, function(ctx)
  return kind.cluster(ctx, { k8s_version = "1.31.0" })
end)

prova.group("my service", { requires = { "kind", "docker" } }, function(g)
  g:test("runs in Kubernetes", function(t)
    local c = t:use(cluster)
    c:load_image("my-api:test")        -- no registry needed
    -- hand c.kubeconfig to prova-kubernetes to apply manifests and probe
  end)
end)
```

## What this plugin does and does not do

It owns the **cluster lifecycle**: create a disposable cluster, wait for its control plane, load
local images into it, tear it down. Nothing else.

Driving Kubernetes — applying manifests, querying resources, waiting for a rollout, port-forwarding
to a Service — belongs to [prova-kubernetes](https://github.com/prova-rs/prova-kubernetes), which
takes any kubeconfig and so works against kind, EKS, or a shared dev cluster alike. Hand it
`cluster.kubeconfig`.

## Guarantees

- **Disposable.** Every provision creates a uniquely-named cluster and deletes it when the scope
  ends. There is no reuse and no adoption, so a proof can never pass against a cluster someone else
  dirtied.
- **Isolated.** The kubeconfig is written into the scope's temp directory. `~/.kube/config` is never
  read or written, and teardown only ever deletes its own cluster by name.
- **Honest readiness.** `kind.cluster` returns once the control-plane node reports Ready. That is
  *not* workload readiness — for "my deployment rolled out", use prova-kubernetes' wait facet.
- **Skips, never fails.** Gate your tests with `requires = { "kind", "docker" }` and they skip
  cleanly on machines without them.

## API

`kind.cluster(ctx, opts?)` → `kind.Cluster`

`opts`: `name`, `image`, `k8s_version`, `timeout`. `image` and `k8s_version` are mutually exclusive.

The returned cluster carries `name`, `kubeconfig` (path), `kubeconfig_content`, `context`, and
`api_url`, plus two methods:

- `cluster:load_image(tag)` — load a local image into the nodes, no registry. Chainable.
- `cluster:run(subcommand)` — raw `kind` subcommand against this cluster; `--name` is appended for
  you. Returns stdout.

````

- [ ] **Step 2: Verify no stale placeholder text remains**

Run: `cd ~/prova-rs/prova-kind && grep -n "greet" README.md init.lua library/kind.lua proofs/kind_test.lua`

Expected: no output. Every trace of the archetype's placeholder API is gone.

- [ ] **Step 3: Commit**

```bash
cd ~/prova-rs/prova-kind
git add README.md
git commit -m "docs: document the real API and its guarantees

Replaces the archetype's greet placeholder with the cluster factory, and
states the guarantees consumers actually depend on: clusters are
disposable, the kubeconfig is isolated from ~/.kube/config, readiness is
control-plane readiness rather than workload readiness, and missing tools
skip rather than fail."
```

---

## Out of scope for v1

These are recorded in the spec as deferred. Do **not** implement them here:

- Multi-node clusters (needs `--config` YAML generation)
- `--retain` on creation failure (needs a `PROVA_KIND_RETAIN=1` gate)
- `extraPortMappings` (same `--config` machinery)
- A pluggable `prova.containerized` backend (requires an upstream seam in prova core — an RFC, not a change here)

## Known gap

Proving that teardown actually deleted the cluster is not directly possible inside the scope that owns it: the assertion would run before the cleanup does. Task 2 Step 5 checks it manually via `kind get clusters`. Closing it properly needs an ordered dependent test or a nested context, and is deliberately left open rather than faked.
