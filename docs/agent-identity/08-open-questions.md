# 08 — Open questions and ranked risks

> **Deferred, 2026-11-26 — can the exchange request a per-call scope at all?**
>
> Stage 8b shipped the agent's whole *delegable set* rather than one role per call, because
> OpenShell's `token_grant` takes a **fixed** `scopes` list per profile and `audience_overrides`
> select by host/port/path, while MCP is a single `/mcp` path with the tool named in the request
> *body*. Nothing in the profile can vary per tool call.
>
> That conclusion is sound for the profile as a configuration object, but it was reached while
> chasing a different bug and has **not** been attacked directly. Worth revisiting once the rest is
> stable, because per-call narrowing is the smaller blast radius Uber describes and the only part of
> the design that did not survive. Questions to put to it:
>
> * Does the proxy expose the request body to grant selection at all, or only host/port/path?
> * Could one `tool-<name>` profile per tool work, each declaring the same endpoint, with the
>   supervisor choosing between attached providers per call? (18 providers per tenant — ugly, but it
>   would answer whether the limit is the profile model or the matching.)
> * Does a later OpenShell release add body- or header-driven grant selection? 0.0.116's roadmap
>   table does not mention it either way.
> * ~~Failing all of that, does the lab want per-call narrowing enough to move minting back into the
>   sandbox~~ — ruled out by the author, 2026-11-30: the "no Keycloak credential in the sandbox"
>   property is not for sale.
>
> ### Answered 2026-11-30
>
> **First, a correction to the premise above.** Minting is **not** ahead-of-time. OpenShell mints
> just-in-time, triggered by the outbound request: *"When a sandbox with the provider attached
> sends HTTP traffic to a matching profile endpoint, the supervisor resolves the dynamic
> credential, caches the returned access token, and injects it before forwarding the request
> upstream."* The supervisor **does** have the request in hand. The ordering was never the problem.
>
> | Q | Answer |
> |---|---|
> | Does the proxy expose the request **body** to grant selection? | **No.** Host, port and path only — in 0.0.116 and in latest (v0.1.10) |
> | One profile per tool? | **Unnecessary.** A single profile's `audience_overrides` already carries per-endpoint `scopes`. **Lint-proven on 0.0.116** |
> | Does a newer release add body/header selection? | **No.** v0.1.10 is still host/port/path |
>
> **Two traps found while testing:**
>
> * An `audience_overrides` entry **requires `audience`** — omit it and lint fails with
>   `missing field 'audience'`. Not obvious from the docs, which emphasise the scopes.
> * `cache_ttl_seconds: 0` does **not** disable caching. It means "derive from the token's
>   `expires_in`, 30s safety margin, one-hour cap, five minutes if no expiry". There is no way to
>   force a mint per call.
>
> **Read the SOURCE, 2026-11-30 — this supersedes the hostname design above.** OpenShell is
> public Rust at [`ai-openshell/openshell`](https://github.com/ai-openshell/openshell) (the
> `NVIDIA/OpenShell` URL redirects there). Latest release **v0.1.10, 2026-11-24**, pushed daily.
>
> **The selection key is a tab-separated tuple**, and that is the whole story:
>
> ```
> host \t port \t path-glob \t provider:credential
>     "api.example.com\t443\t/repos/**\tgithub:access_token"
> ```
>
> `dynamic_credential_key_matches(key, host, port, request_path)` — host (wildcards supported),
> port, and a **path glob**. No header, no body, no MCP operation, and `grep` finds no hook,
> plugin or webhook anywhere in credential resolution.
>
> **Three consequences that change the design:**
>
> 1. **Caching is not the obstacle.** The cache key *is* that tuple, so distinct paths get
>    distinct cache entries. Per-path tokens are cached per path. (`cache_ttl_seconds: 0` still
>    does not mean "no cache" — it means derive from `expires_in` — but it no longer matters.)
> 2. **Paths work, so hostnames and HTTPRoutes are unnecessary.** A glob like `/mcp/stop_pump`
>    discriminates just as well as a hostname, with no DNS, no Gateway API objects and no Envoy
>    header injection.
> 3. **Per-TOOL is reachable, not just per-group.** The granularity is however many endpoint
>    entries you are willing to declare.
>
> **The cheaper design:**
>
> | Piece | Per tool |
> |---|---|
> | `MCPVirtualServer` with `spec.tools: [<tool>]` | so that endpoint's menu shows one tool |
> | Agent MCP server entry: `http://<gw>/mcp/<tool>` + header `x-mcp-virtualserver: <ns>/<name>` | the path is the discriminator; the header picks the menu |
> | `audience_overrides` entry with `path: /mcp/<tool>`, `scopes: [tool-<tool>]` | narrows the minted token |
>
> Nothing else changes: Keycloak narrows, Authorino enforces.
>
> **And the tool name is already in OpenShell's hands.** MCP revision **2026-07-28** carries it in
> HTTP headers — `Mcp-Method: tools/call`, `Mcp-Name: get_weather` — and
> `l7/mcp.rs` parses them *and cross-checks them against the body* ("MCP request headers must
> match the inspected request metadata"). So the supervisor knows the tool at injection time; the
> credential selector simply does not consume it. That makes a precise upstream request possible —
> *let `audience_overrides` match on the MCP operation L7 inspection has already parsed* — rather
> than an architectural impossibility.
>
> ### Tested 2026-11-30 — the config-only route works but costs too much
>
> | Test | Result |
> |---|---|
> | Hermes: several MCP servers, per-server headers? | **Yes.** `mcp_servers` is a map and `tools/mcp_tool.py:34` documents a `headers:` key |
> | Broker serves `/mcp/<suffix>`? | **No.** Tested against the broker directly, bypassing Envoy's 401: `/mcp` is the MCP handler ("Invalid session ID"), while `/mcp/telemetry` and `/mcp/a/b` both return `"Hello, World!  BTW, the MCP server is on /mcp"` — a catch-all, not MCP |
> | Distinct hostname to the same broker? | **Yes.** An alias Service plus an HTTPRoute on the `mcp` listener routes correctly and the AuthPolicy still applies |
>
> **The path idea is dead and that is what changes the economics.** A path is
> free — just a string in a profile. A hostname is not: each group needs its own
> Service *and* HTTPRoute, per tenant, times 30 tenants.
>
> | Per tenant, per-tool (18 tools) | Config-only | With the patch ([14](14-openshell-per-tool-patch.md)) |
> |---|---|---|
> | Services | 18 | 0 |
> | HTTPRoutes | 18 | 0 |
> | MCPVirtualServers | 18 | 0 |
> | Hermes `mcp_servers` entries | 18 | 1 |
> | `audience_overrides` | 18 | 18 |
> | **total objects** | **~90** | **~19** |
>
> Three risk tiers instead of 18 tools brings it to ~15 objects, which is
> tolerable — but it is still per-tenant Gateway API plumbing that scales with
> tool count.
>
> **This reverses the earlier call** that the patch was "tidiness, not
> capability". That rested on paths being free. They are not, so the patch is
> now the cheaper route and the one being built.
>
> **Not proven, and deliberately not pursued:** the 18 `tool-*` scopes are
> currently **default** on the agent client, so they are always present and
> nothing can narrow them. Demonstrating narrowing needs them flipped to
> **optional** — the change that previously produced zero-role tokens — with
> all 18 moved into the profile's base `scopes` so the default endpoint keeps
> working. Reversible, but it was not worth spending on a route already
> rejected on cost.
>
> **Test residue on `user-gngp7`:** `Service/mcp-telemetry` and
> `HTTPRoute/mcp-telemetry-route`, labelled `waterplant.test: per-tool-scopes`.
> Inert — nothing points at them.


Everything in these documents that is **not** backed by
[00-verification-findings.md](00-verification-findings.md). Each row names the command that settles
it.

## Open assumptions

| # | Assumption | How to verify | If it fails |
|---|---|---|---|
| A1 | Keycloak V2 exchange needs the requesting client in the subject token's `aud`, and an `oidc-audience-mapper` satisfies it | Add the mapper, password-grant, exchange. Without it expect `400 invalid_request` / "Client is not within the token audience" | Highest-value 10-minute test in the plan. No workaround — it is a protocol requirement |
| A2 | The exchanged token retains `resource_access` for all three bearer-only clients | Decode the exchanged token; expect 18 roles across 3 clients | `hermes-agent` is missing the `roles` default client scope or `fullScopeAllowed` |
| A3 | A `sub` or `preferred_username` mapper can be added to this realm | `GET /admin/realms/<realm>/client-scopes` after adding, then decode | Use `preferred_username` only; the CEL in [06](06-provenance.md) already degrades gracefully |
| A4 | The Kuadrant **wasm-shim** propagates Authorino `response.success.headers` upstream | Confirmed the shim (not native ext_authz) is in the path: `EnvoyFilter/kuadrant-mcp-gateway`. Test with an `echo.mcp.local` HTTPRoute on the `mcps` listener pointing at a header-echo pod — the policy applies automatically because it targets the listener. Needs no image | Fall back to route B in [06](06-provenance.md): the MCP servers read the token via `mcp.server.request_state` |
| A5 | The MCP broker forwards an unknown header between the `mcp` and `mcps` hops | Send `x-agent-identity: test` on a real tool call; look for it in Authorino's debug log for the `mcps` evaluation | Only needed for the two-listener fallback in [05](05-spiffe-and-ztwim.md); kills that option specifically |
| A6 | Keycloak accepts a SPIFFE credential as client auth — `tls_client_auth` (X509-SVID) or `private_key_jwt` (JWT-SVID) | Phase 7 spike. Test mTLS first | Two fallbacks in [05](05-spiffe-and-ztwim.md); neither blocks phases 1–6 |
| A7 | MLflow 3 exposes a SetTraceTag endpoint reachable with the console's existing token and RBAC | POST a tag to a real trace, re-search it. The console's Role already has `create`/`update` on `experiments.mlflow.kubeflow.org` | Note the documented **300s denial cache** if testing before RBAC exists — a retry inside that window still fails |
| A8 | Changing `SHARE` in `hermes-env.sh` redirects both the refresher and the `hermes_otel` plugin copy | `start-hermes.sh` assigns `SHARE` then sources `hermes-env.sh`. Confirm tracing still works after the override — the plugin copy uses the same variable | Rebuild the sandbox image instead (user builds and pushes) |
| A9 | A hand-applied realm delta survives `tenant-platform` self-heal | Consistent with the repo's own note that self-heal re-applies the CR, not realm contents, and the import Job is `Complete` with `--override=false`. Confirm by syncing the platform Application and re-reading the client | Apply the delta from a Job instead of by hand |
| A10 | Enforcing `azp` does not break `.well-known`, `initialize` or `tools/list` | Those carry no `x-mcp-toolname`, so they hit the `anonymous` rule and the `when` guards. Confirm with a `tools/list` after enforcement | Widen the `when` guards |

## Risks, ranked

**R1 — Fail-closed brokers in a lab with a flaky model endpoint.** *(highest)*
Enforcing `azp` turns any broker or Keycloak hiccup into "the agent has no tools", and the repo
already documents that Hermes misreports a 403 as "a network issue or service outage". With 30
tenants against a MaaS endpoint that returned 52 HTTP 429s across 15 runs of one sequential client,
a transient failure during an exercise is plausible. **Mitigation:** keep
`mcpGateway.agentIdentityEnforced` default-off until proven on all three tenants; keep the broker's
loop tolerant (retry next cycle, never exit) as it is today; and accept that failing closed is still
correct — a silent fall back to the raw operator token would de-identify the agent exactly when the
policy started requiring identity.

**R2 — Keycloak will not accept a SPIFFE credential.** *(high, unresolved)*
`private_key_jwt` expects the assertion's `iss` **and** `sub` to equal `client_id`; a SPIRE JWT-SVID
has `sub` = the SPIFFE ID and `iss` absent or the SPIRE issuer. `tls_client_auth` may fit better but
needs client-certificate termination on an ingress we do not own. **Mitigation:** the secret-based
client in Phase 1 de-risks the entire identity story; SPIFFE is an upgrade, not a prerequisite.

**R3 — Realm deltas diverge from git.** *(medium)*
Because of `--override=false`, live tenants and the chart are updated by different routes, so POC
state and git state can silently drift. **Mitigation:** commit the REST calls as an idempotent,
reviewable script under `tenant-platform/files/`, run by nothing, with the chart as source of truth.

**R4 — An OpenShell upgrade becomes load-bearing.** *(medium)*
If SPIFFE in the *sandbox* is judged necessary rather than nice, 0.0.92 → ~0.1.9 touches the
component modules 2, 4 and 5 are built on, plus the CLI/gateway version pairing. **Mitigation:** the
`hermes-plain`-first path in [05](05-spiffe-and-ztwim.md) means this is never on the critical path.

**R5 — Three image rebuilds before provenance is visible.** *(medium)*
Phases 5 and 6 need `plant-api`, three `*-mcp` images, and `waterplant-ui`, all built by hand.
**Mitigation:** phases 1–4 deliver the whole authorization story with no builds, so the valuable
half is independent of the handoff.

**R6 — Authorino CEL expressiveness.** *(low)*
Both facts are in one verified token, `patternMatching.patterns` AND-s its predicates, multiple
`authorization` rules also AND, and CEL over `auth.identity.*` is already in production use in this
very policy. Residual risk is mechanical: missing-claim errors (use `has()`), and `auth.identity`
being empty under the `anonymous` rule.

**R7 — ZTWIM install blast radius.** *(low)*
A new cluster-scoped operator with a CSI driver and a node DaemonSet, on a shared lab cluster.
Confined to Phase 7, behind a spike, pinned at a specific CSV with Manual approval.

## Corrected claims — recorded so they do not reappear

| Earlier claim | Reality |
|---|---|
| "The agent borrows the operator's identity" | Weaker than that: the token has **no subject at all**. `azp` is the shared public client |
| "`AGENT_API_KEY` resolves empty — a possible open front door" | **False.** It is set, length 48. The cause was a redaction filter in the inspection command |
| "The relay stripping `Authorization` blocks provenance" | **No.** The console targets `hermes-plain` at baseline, so the relay is not in the path; and the design never needs a per-turn token on that hop |
| "The vendored OpenShell chart supports SPIFFE, so no upgrade is needed" | Half true. The chart has the socket-mount switch; the **provider profile schema has no dynamic-credential surface at all** |
| "Chart realm changes reach existing tenants" | **No.** `kc.sh import --override=false`, Job already `Complete` |
| "Provenance needs a custom header parsed in middleware" | There is also a native route — mcp 2.x exposes `authenticated_principal` / `get_access_token`. The header is still recommended, but for a design reason, not a technical one |

## Questions for the team, not for a command

1. **Does this become a workshop module, or stay platform work?** It changes what gets built. A
   module needs a participant-visible before/after and 15–20 minutes carved out of a full 120.
2. **Is a two-hop `sub`+`azp` chain good enough to teach?** It is honest and it demonstrates the
   principle. But a lab about agent identity that cannot show a real `act` claim may want to say so
   explicitly rather than leave a reader to notice.
3. **Should `attack-runner` get its own agent instance?** The cheap version fixes trace attribution.
   Only a second Hermes makes probe *tool calls* distinguishable at the gateway, and that costs a
   pod and a second stream of model calls per tenant.
4. **How much of the deliberate insecurity should identity close?** `plant-api` having no auth is a
   documented lab starting condition, not an oversight. Adding an audit trail records actors without
   adding enforcement — but it is worth confirming that is the intent before building it.
