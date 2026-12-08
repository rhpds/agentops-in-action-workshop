# 14 — The OpenShell patch for per-tool token minting

**Status (2026-12-01): built, pushed, and deployed to one test tenant. The
gateway/CLI half is proven in-cluster; the supervisor half is not yet. Work is
paused; nothing is committed in the fork.** See [Where it stands](#where-it-stands).

## Where the code is

| | |
|---|---|
| Fork | `https://github.com/RHRolun/openshell` (upstream is `ai-openshell/openshell`; the `NVIDIA/OpenShell` URL redirects there) |
| Local clone | `C:\Users\lundb\Documents\RedHat_Job\openshell` — **the only source of record**. Cloned with `core.autocrlf input`, so the working tree is LF and the diff is clean. |
| Build copy | `~/src/openshell-build` (WSL). A plain copy, **not a git repo**, kept on the Linux filesystem because `/mnt/c` is slow. Verified byte-identical to the clone for every patched file. |
| Branch | `per-tool-scopes`, based on tag **`v0.0.116`** (`d1155aa70`) |
| Images | `quay.io/rlundber/openshell-{gateway,supervisor,cli}:per-tool-2` — public |

Based on 0.0.116, not `main`, because that is what the cluster runs. `main` is
**933 commits / ~3 months** ahead, so upstreaming later means a port, not a
cherry-pick.

**The diff is uncommitted working-tree changes** — a stray `git checkout`
loses it. Commit to `per-tool-scopes` before doing anything else in that clone.

## What problem it solves

Credential selection keys on **host, port and path only**:

```
host \t port \t path-glob \t provider:credential
```

Every MCP tool call goes to the same URL with the tool named in the *body*, so
one endpoint can only ever mint one set of scopes. Verified identical in
`v0.0.116`, `v0.1.10` and `v0.1.11-pre.3` — **no upstream release has this**.

The supervisor already parses the body before policy evaluation, and
`JsonRpcCallInfo.tool` is documented as "MCP `tools/call` tool name when
known". The tool name is in hand at injection time; it simply never reached
the selector.

## The change

Six files, 527 insertions, fmt-clean:

| File | What |
|---|---|
| `proto/openshell.proto` | `mcp_method` (6), `mcp_name` (7) on `ProviderCredentialTokenGrantAudienceOverride` |
| `crates/openshell-providers/src/profiles.rs` | serde fields on `TokenGrantAudienceOverrideProfile`; proto round-trip in both directions; **validator fix** (below); 3 tests |
| `crates/openshell-server/src/grpc/provider.rs` | `dynamic_credential_key_with_mcp()`, `mcp_selector_for_override()`; the override loop emits an MCP-qualified key when declared |
| `crates/openshell-supervisor-network/src/l7/token_grant_injection.rs` | `McpCallSelector`; `parse_dynamic_credential_key()`; matcher takes the selector; `mcp_selector_specificity()`; `inject_if_needed` signature; 5 tests |
| `crates/openshell-supervisor-network/src/proxy.rs` | capture the selector where the body is already parsed (hoisted to function scope — the capture is inside a block that closes before injection runs) |
| `crates/openshell-supervisor-network/src/l7/relay.rs` | the two non-MCP relay call sites pass `None` |

Key encoding gains a self-describing fifth field:

```
host \t port \t path \t mcp=tools/call/stop_pump \t provider:credential
```

A key without `mcp=` carries no constraint, so existing profiles are
unaffected. Specificity orders selection: tool-qualified (20M) >
method-qualified (10M) > unqualified (0).

**Deliberate decisions worth keeping:**

* A tool-qualified key **never** matches non-MCP traffic — otherwise a narrow
  credential leaks onto unrelated requests.
* **Batches are excluded.** A JSON-RPC batch can name several tools; minting
  one token for the most-privileged would silently *widen* the blast radius
  this exists to narrow. Batches fall back to the unqualified key.
* The selector is a parameter, not a field on `L7EvalContext` — that struct has
  **70 construction sites** and derives `Default` only in test builds.

## Three things in-cluster testing found that unit tests did not

### 1. The ambiguity validator rejected every per-tool profile

`validate_token_grant_audience_overrides` compared overrides on
host/port/path/score only. Three overrides on one endpoint — the whole point —
lint as a three-way ambiguity:

```
credential 'gateway_token' has ambiguous token_grant audience_overrides
at indexes 0 and 1 for <host>:8080 path selectors '/mcp' and '/mcp'
```

The original 19 tests all exercised the *matcher*; none exercised the
*validator*. **Fix:** `TokenGrantOverrideBinding` carries the selector, and two
overrides collide only when their selectors are identical. Differing selectors
resolve at request time by specificity, exactly as differing host/path
patterns already resolve by `score`. Proven differentially in-cluster: same
profile, same command — stock CLI gives 3 errors, patched CLI passes.

### 2. It needs a third image: the CLI

Lint **and import** validate client-side in `openshell-providers`, before the
request ever reaches the gateway. A stock CLI rejects the profile, so a
patched gateway alone never sees it. The bridge's `get-openshell-cli` init
container populates `/tools/openshell` for the supervisor container — that
init container has to be patched too, not just the `cli` container.

### 3. `protocol: rest` silently disables the whole feature

JSON-RPC bodies are parsed only when `l7_config.config.protocol.is_jsonrpc_family()`,
which is `JsonRpc | Mcp` **only** (`openshell-policy/src/l7_validate.rs`).
The lab's live `waterplant-mcp-profile.yaml` declares **`protocol: rest`**,
so `mcp_call` is always `None` and every tool falls through to the unqualified
override. With all three patched images deployed, per-tool scoping on the real
profile would look correct and be inert.

Fix requires `protocol: mcp` on that endpoint. `mcp` **rejects `access:`
presets** — use `rules` or `mcp.allow_all_known_mcp_methods: true`.

## Two silent-downgrade paths still open

* **No `deny_unknown_fields`** anywhere in the profile parser. A stock CLI
  accepts an `mcp_method` profile, lints clean, imports — and ignores the
  selectors. A cluster that looks per-tool-scoped would not be. Add it before
  upstreaming.
* **`protocol: rest`** (above). Same shape: no error, no scoping.

## The hazard a reviewer must see

**Version skew is unsafe.** An older supervisor parses keys with `splitn(4)`,
which folds the `mcp=` field into the provider tail it ignores — so it would
match a tool-qualified key for **any** request to that endpoint and apply
tool-scoped credentials to the wrong tool. Gateway and supervisor must be
upgraded together. Commented in `provider.rs` at the key builder.

## Building it

The shipped `deploy/docker/Dockerfile.*` only **COPY** prebuilt binaries;
building them without `tasks/scripts/stage-prebuilt-binaries.sh` ships a stale
binary and looks like success. Three self-contained Containerfiles on the
branch compile from source:

```bash
podman build --platform linux/amd64 -f Containerfile.supervisor-selfbuild -t <reg>/openshell-supervisor:<tag> .
podman build --platform linux/amd64 -f Containerfile.gateway-selfbuild    -t <reg>/openshell-gateway:<tag> .
podman build --platform linux/amd64 -f Containerfile.cli-selfbuild        -t <reg>/openshell-cli:<tag> .
```

**libc differs per image**, which is easy to get wrong:

| image | builder | runtime | why |
|---|---|---|---|
| supervisor | `rust:1.95-alpine` (musl, static-pie) | `alpine:3.22` | upstream default `SUPERVISOR_LIBC=musl`; binary at `/openshell-sandbox` |
| gateway | `rust:1.95-trixie` (glibc) | `distroless/cc-debian13` | Z3 via `--features bundled-z3` needs C++20 `<format>` → GCC 13+, so **trixie not bookworm** |
| cli | `rust:1.95-alpine` (musl, static-pie) | `ubi9/ubi-minimal` + `openssh-clients` | UBI9 is glibc 2.34, the Rust builders ship 2.41 — a glibc build fails at exec. Static musl runs anywhere, keeping the RHEL userland (and the bridge's ssh) identical to the image it replaces |

All binaries self-report `--version 0.0.0` (workspace default; upstream stamps
the version at release). **Only the digest distinguishes a patched image from
stock.**

## Deploying it

Plain Helm values on the vendored subchart — `image.{repository,tag}` for the
gateway, `supervisor.image.{repository,tag}` for the supervisor, written into
`gateway.toml` as `supervisor_image`. **Set both tags explicitly**: the helper
falls the supervisor tag back to `image.tag` then `AppVersion`. The CLI is
`bridge.openshellCliImage`, used by both the `cli` container and the
`get-openshell-cli` init container.

`supervisor_image` only applies to **newly created** sandboxes. The `Sandbox`
CR pins the supervisor reference in its own pod template, so deleting the pod
recreates it with the stock supervisor. An existing sandbox must be recreated,
not restarted. (A new throwaway sandbox is the cheap way to test.)

Delivery is a Kubernetes image volume; the pod shows
`openshell-supervisor-bin → <reference>`.

## Where it stands

**Proven in-cluster (user-gngp7, cluster pcf7f):**

* Validator fix, differentially (stock 3 errors → patched passes).
* Full gateway round-trip: import → proto storage → export returns all three
  overrides with selectors intact, unqualified one carrying no `mcp_*`.
* `supervisor_image` delivers the patched supervisor to a new sandbox
  (`Pulling image quay.io/rlundber/openshell-supervisor:per-tool-2`).
* 134/134 tests `openshell-providers`, 19/19 `openshell-supervisor-network`.

**Not proven:** the supervisor selecting the tool-qualified key at egress. A
`tools/call` through the probe sandbox returned **403, not 502** — a failed
token grant returns bad-gateway, so 403 means no injection was attempted and
the endpoint binding was not active. Three things stand in the way, none
quick: the probe provider holds a dummy subject token; the realm has no
`waterplant-danger`/`waterplant-tools` audiences or `tool:*` scopes to issue
against; the probe endpoint is not credential-bound (reason not yet found).

Note `env_count=0` from `GetSandboxProviderEnvironment` is **normal** — the
placeholder is never an env var, the supervisor injects the header at egress.
Hermie has no `MCP_GATEWAY_TOKEN` in its env either.

**Cluster state left behind on pcf7f / user-gngp7 (2026-12-01):** per-tool-2
images hand-applied with ArgoCD auto-sync on `user-gngp7-openshell`
**suspended**; probe sandbox `default--pertool-probe`; providers and profiles
`pertool-test`, `pertool-mcp`; earlier `Service/mcp-telemetry` and
`HTTPRoute/mcp-telemetry-route` (label `waterplant.test: per-tool-scopes`).
Backups of the three modified objects are in the session scratchpad
`restore/`. Restoring auto-sync reverts all three images.

## Next steps when resumed

1. Commit the diff to `per-tool-scopes`.
2. Add `deny_unknown_fields` to the profile structs; rebuild all three.
3. Find why the probe endpoint was not credential-bound (compare against the
   live `waterplant-mcp` binding; `protocol: mcp` vs `rest` is the likely
   variable).
4. Realm: add client scopes for the test audiences, give the probe provider a
   real operator token, then observe the requested `aud`/`scope` at the token
   endpoint to prove selection.
5. Decide `protocol: mcp` for the lab's own `waterplant-mcp-profile.yaml`.

## Relation to the config-only route

The config-only route (one HTTPRoute + Service alias per *group* of tools, so
the URL differs) reaches per-group scoping with no OpenShell change — but it
costs ~90 Kubernetes objects per tenant against ~19, and gives per-*group*
rather than per-*tool* tokens. This patch removes the need for a distinct URL
per tool. See [08-open-questions.md](08-open-questions.md).
