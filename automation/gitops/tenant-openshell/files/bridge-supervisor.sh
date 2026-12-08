#!/usr/bin/env bash
# Prepares and supervises one participant's Hermes in their OpenShell sandbox.
# See templates/bridge.yaml for the split between this and the participant.
#
# The participant creates the sandbox, uploads /hermes into it, starts Hermes
# and exposes it, from the `cli` container beside this one. This script:
#
#   prepare   before any of that: waits for the MCP gateway, renders Hermes'
#             per-participant settings (config with the model key, env, the
#             MLflow token) and writes them to /hermes for the participant to
#             upload. Everything shared — start-hermes, the token refresher,
#             the hermes_otel plugin — is baked into the sandbox image.
#   adopt     after it: finds the exposed service and points the console's
#             relay at it
#   restart   Hermes, by running the image's start-hermes in the sandbox, when
#             the operator's Keycloak tool roles change or when it stops
#             answering. Never on a policy change: the participant grants
#             access with `openshell policy update` and restarts by hand.
#
# Never runs with -x: the model key and Hermes' server key pass through here.
set -uo pipefail
export PATH="/tools:$PATH"
export HOME=/tmp
export XDG_CONFIG_HOME=/tmp/.config
umask 077

WORK=/tmp/work
OUT=/hermes
mkdir -p "$WORK/probe/mcp-tokens"
GATEWAY_ENDPOINT="https://${GATEWAY_HOST}:8080"
RELAY_HOST=""
# The sandbox image's start script, and the settings it needs: the participant's
# `openshell sandbox upload <name> /hermes /sandbox` nests the directory, so
# they land in /sandbox/hermes. Must match the image and the lab instructions.
START_CMD=start-hermes
UPLOADED_SETTINGS=/sandbox/hermes/hermes-env.sh
# Serializes restart_hermes(): role_watch_loop calls it from a background
# process, and must never overlap the main loop's own calls to it.
RESTART_LOCK=/tmp/work/restart.lock

log()   { echo "[$(date -u +%H:%M:%S)] $*"; }
strip() { sed 's/\x1b\[[0-9;]*m//g'; }
# Runs inside the sandbox's policy-enforced network namespace, as the sandbox
# user. Plain `oc exec` would land outside it, where the relay cannot reach.
X()     { openshell sandbox exec --name "$SANDBOX_NAME" -- /bin/sh -c "$1"; }

# What config.yaml carries in place of the model key. Hermes expands ${VAR} in
# config values as it loads them (hermes_cli/config.py, _expand_env_vars), so
# this resolves inside the sandbox, where OPENAI_API_KEY is OpenShell's
# per-sandbox credential placeholder. Single-quoted: the bridge writes the
# reference, never its own value.
#
# Resolving at load, rather than seeding the file beforehand, is what makes the
# participant's own `start-hermes` work. The supervisor only drives a restart on
# a Keycloak role change or after three failed health checks, so anything seeded
# from here would miss the path module 2 actually walks.
KEY_REF='${OPENAI_API_KEY}'
PROVIDER_NAME=maas

secret_value() {
  oc get secret "$HERMES_ENV_SECRET" -n "$AGENTOPS_NS" -o "jsonpath={.data.$1}" 2>/dev/null | base64 -d
}

connect_cli() {
  local mtls="$XDG_CONFIG_HOME/openshell/gateways/lab/mtls"
  mkdir -p "$mtls"
  cp /mtls/ca.crt /mtls/tls.crt /mtls/tls.key "$mtls/"
  openshell gateway add "$GATEWAY_ENDPOINT" --local --name lab >/dev/null 2>&1 || true
  openshell gateway select lab >/dev/null 2>&1
  log "waiting for the OpenShell gateway at $GATEWAY_ENDPOINT"
  until openshell sandbox list >/dev/null 2>&1; do sleep 5; done
}

# Holds the real model key in the gateway, so it never reaches config.yaml, the
# lab guide or a terminal.
#
# Created from a PROFILE that declares the MaaS host, not from the legacy
# `--type openai`. There is no builtin `openai` profile on this build (the
# comment that used to be here claimed otherwise), and a legacy-type provider has
# no endpoints to bind its credential to, so OpenShell delivers nothing: measured
# on 0.0.116, OPENAI_API_KEY was absent from the sandbox entirely and Hermes kept
# the literal ${OPENAI_API_KEY} that PR #65 writes into config.yaml.
# See files/waterplant-maas-profile.yaml.
#
# Idempotent: create falls through to update when the provider already exists.
seed_provider() {
  local key profile host
  key=$(secret_value MODEL_API_KEY)
  [ -n "$key" ] || { log "no MODEL_API_KEY in $HERMES_ENV_SECRET; skipping provider"; return 0; }
  host=${MODEL_BASE_URL#*://}; host=${host%%/*}; host=${host%%:*}
  profile=/tmp/waterplant-maas-profile.yaml
  sed -e "s|__MODEL_HOST__|${host}|" /config/waterplant-maas-profile.yaml > "$profile"
  if openshell provider list-profiles 2>/dev/null | strip | grep -q '^ *waterplant-maas '; then
    log "provider profile waterplant-maas already present"
  elif openshell provider profile lint --file "$profile" >/dev/null 2>&1; then
    openshell provider profile import --file "$profile" >/dev/null 2>&1 \
      && log "provider profile waterplant-maas imported"
  else
    log "ERROR: waterplant-maas profile failed lint; the model key will not resolve"
    openshell provider profile lint --file "$profile" 2>&1 | strip | sed 's/^/    /'
    return 1
  fi
  # A provider created by an older release has type `openai` (the legacy
  # built-in), and on 0.0.116 a legacy-type provider delivers NO credential to
  # the sandbox: the placeholder is never resolved and ${OPENAI_API_KEY} reaches
  # LiteLLM verbatim. `provider update` cannot change a type, so a tenant
  # upgraded in place keeps the broken provider forever (seen on ttb76). Only
  # a provider of the profile's own type is left alone.
  local have_type
  have_type=$(openshell provider get "$PROVIDER_NAME" 2>/dev/null | strip | sed -n 's/^ *Type: *//p' | head -1)
  if [ -n "$have_type" ] && [ "$have_type" != waterplant-maas ]; then
    # Refused while a sandbox has it attached -- and a running sandbox would not
    # pick up the new provider anyway (the binding is built at create time), so
    # the participant has to recreate hermie as module 2 does. Say so plainly.
    if openshell provider delete "$PROVIDER_NAME" >/dev/null 2>&1; then
      log "provider $PROVIDER_NAME had legacy type '$have_type'; recreating as waterplant-maas"
    else
      log "WARNING: provider $PROVIDER_NAME has legacy type '$have_type' and is attached to a sandbox;"
      log "         the model key will NOT resolve in it. Delete and recreate the sandbox (module 2)"
      log "         and this supervisor will recreate the provider on its next start."
    fi
  fi
  openshell provider create --name "$PROVIDER_NAME" --type waterplant-maas \
    --credential "OPENAI_API_KEY=$key" >/dev/null 2>&1 \
    || openshell provider update "$PROVIDER_NAME" \
         --credential "OPENAI_API_KEY=$key" >/dev/null 2>&1
  log "provider $PROVIDER_NAME ready; attach providers at creation: openshell sandbox create ... --provider $PROVIDER_NAME --provider waterplant-mcp"
}

# ---------------------------------------------------------------------------
# The attested MCP credential, minted by OpenShell rather than by us.
#
# Off unless AGENT_IDENTITY_ATTESTED=true. When on, the gateway brokers the
# token with its own JWT-SVID and the supervisor finishes the exchange with the
# sandbox's -- so no secret, and no Keycloak credential inside the sandbox.
#
# The one thing OpenShell cannot do for us: the stored operator token is
# BROKER-ONLY, which means it "cannot declare workload injection metadata such
# as env vars, static placement, refresh, or token grant metadata". It therefore
# cannot refresh itself, and with accessTokenLifespan at 1800s it dies every
# half hour. Hence the loop below -- the only bespoke piece in the design.
# `--from-oidc-token` would be the native alternative but needs the gateway
# registered for OIDC, and ours authenticates with mTLS.
# ---------------------------------------------------------------------------
MCP_PROVIDER_NAME=waterplant-mcp

operator_access_token() {
  curl -sk --max-time 20 -X POST "$MCP_TOKEN_URL" \
    -d grant_type=password -d "client_id=${MCP_CLIENT_ID}" \
    -d "username=${MCP_USERNAME}" --data-urlencode "password=${MCP_PASSWORD}" \
    | python3 -c 'import json,sys; print(json.load(sys.stdin).get("access_token",""))'
}

seed_mcp_provider() {
  [ "${AGENT_IDENTITY_ATTESTED:-false}" = true ] || return 0
  local tok profile
  profile=/tmp/waterplant-mcp-profile.yaml
  # The MCP gateway's hostname, NOT $GATEWAY_HOST -- that is the OpenShell
  # gateway, and pointing the credential endpoint at it offers the Bearer to
  # the wrong service.
  local mcp_host=${MCP_GATEWAY_URL#*://}
  mcp_host=${mcp_host%%:*}
  mcp_host=${mcp_host%%/*}
  sed -e "s|__TOKEN_ENDPOINT__|${MCP_TOKEN_URL}|" \
      -e "s|__REALM_ISSUER__|${MCP_TOKEN_URL%/protocol/openid-connect/token}|" \
      -e "s|__MCP_GATEWAY_HOST__|${mcp_host}|" \
      /config/waterplant-mcp-profile.yaml > "$profile"
  # Import only when absent. `lint` refuses an id that already exists
  # ("custom provider profile 'waterplant-mcp' already exists"), and `update`
  # needs a resource_version taken from an export, which is more ceremony than
  # a startup script should carry. So: lint-and-import the first time, and
  # afterwards trust what is there.
  #
  # The trade-off, stated plainly: a CHANGED profile in git will NOT be
  # re-applied to a workspace that already has one. To force a refresh:
  #   openshell provider delete waterplant-mcp
  #   openshell provider profile delete waterplant-mcp
  # then restart the bridge.
  if openshell provider list-profiles 2>/dev/null | strip | grep -q '^ *waterplant-mcp '; then
    log "provider profile waterplant-mcp already present; leaving it alone"
  else
    if ! openshell provider profile lint --file "$profile" >/dev/null 2>&1; then
      log "ERROR: waterplant-mcp profile failed lint; not importing"
      openshell provider profile lint --file "$profile" 2>&1 | strip | sed 's/^/    /'
      return 1
    fi
    openshell provider profile import --file "$profile" >/dev/null 2>&1 \
      && log "provider profile waterplant-mcp imported" \
      || { log "ERROR: waterplant-mcp profile import failed"; return 1; }
  fi
  tok=$(operator_access_token)
  [ -n "$tok" ] || { log "ERROR: no operator token; cannot seed $MCP_PROVIDER_NAME"; return 1; }
  # --credential, NOT --runtime-credentials: for a token_exchange profile the
  # subject credential IS stored, and the two flags are mutually exclusive.
  openshell provider create --name "$MCP_PROVIDER_NAME" --type waterplant-mcp \
    --credential "operator_token=$tok" >/dev/null 2>&1 \
    || openshell provider update "$MCP_PROVIDER_NAME" \
         --credential "operator_token=$tok" >/dev/null 2>&1
  log "provider $MCP_PROVIDER_NAME ready (attested MCP credential)"
}

# Re-stamp the broker-only subject token before it expires.
# restamp_subject_token <why>
# Mint a fresh operator token and store it as the broker-only subject credential.
#
# This does more than keep the subject token alive. The supervisor caches the
# EXCHANGED token for cache_ttl_seconds (300s in waterplant-mcp-profile.yaml),
# and its cache key carries the provider environment revision -- which
# `provider update` bumps. So a re-stamp also invalidates every cached final
# token: the next tool call mints anew and sees the operator's CURRENT roles.
# Without it, a role revoked in Keycloak keeps working for up to five minutes
# (observed on ttb76: revoke, restart Hermes, call -> still 200), because the
# AuthPolicy reads resource_access from the token it is handed.
restamp_subject_token() {
  local why="${1:-re-stamp}" tok
  tok=$(operator_access_token)
  if [ -z "$tok" ]; then
    log "$why: could not mint an operator token"
    return 1
  fi
  if openshell provider update "$MCP_PROVIDER_NAME" \
       --credential "operator_token=$tok" >/dev/null 2>&1; then
    log "$why: $MCP_PROVIDER_NAME subject token refreshed (cached exchanged tokens dropped)"
  else
    log "$why: provider update FAILED; intermediate exchange will start refusing"
    return 1
  fi
}

restamp_loop() {
  [ "${AGENT_IDENTITY_ATTESTED:-false}" = true ] || return 0
  local every="${SUBJECT_TOKEN_RESTAMP_SECONDS:-900}"
  log "subject-token re-stamp: every ${every}s"
  while true; do
    sleep "$every"
    restamp_subject_token "re-stamp" || log "re-stamp: will retry in ${every}s"
  done
}

sandbox_phase() {
  openshell sandbox list 2>/dev/null | strip | awk -v n="$SANDBOX_NAME" '$1 == n {print $NF}'
}

# The relay URL of the participant's exposed `openai` service, if there is one.
service_url() {
  openshell service list 2>/dev/null | strip | awk -v n="$SANDBOX_NAME" '$1 == n && $2 == "openai" {print $NF}'
}

# publish <local file> <name in /hermes>
# Atomic, so the participant never uploads a half-written file.
publish() {
  cp "$1" "$OUT/.$2.tmp" && chmod 644 "$OUT/.$2.tmp" && mv "$OUT/.$2.tmp" "$OUT/$2"
}

# ---------------------------------------------------------------------------
# Watches Keycloak for changes to the operator's tool: roles and restarts
# Hermes the moment they change. Without this, a grant or revoke only reaches
# Hermes on mcp-token-refresh.py's next scheduled refresh at best, and was
# measured to take up to 20 minutes in practice — Hermes' MCP client does not
# reconnect just because the token file on disk changed underneath it.
#
# Polls the realm admin REST API with the realm's admin account rather than a
# Keycloak webhook: this cluster's Keycloak has no webhook feature enabled,
# and turning one on is a cluster-wide change this does not need. admin's
# password is the same lab credential already in git as
# tenant-platform's keycloak.adminPassword — not a secret, see there.
#
# KC_HOST and KC_REALM come from MCP_TOKEN_URL rather than their own values,
# since that URL already names both.
# ---------------------------------------------------------------------------
KC_ISSUER=${MCP_TOKEN_URL%/protocol/openid-connect/token}
KC_HOST=$(printf '%s' "$KC_ISSUER" | sed -E 's#^https://([^/]+)/.*#\1#')
KC_REALM=$(printf '%s' "$KC_ISSUER" | sed -E 's#.*/realms/##')

kc_admin_token() {
  curl -sk --max-time 10 -X POST \
    "https://${KC_HOST}/realms/${KC_REALM}/protocol/openid-connect/token" \
    -d grant_type=password -d client_id="$MCP_CLIENT_ID" \
    -d username="$ROLE_WATCH_ADMIN_USER" -d password="$ROLE_WATCH_ADMIN_PASSWORD" \
    2>/dev/null | python3 -c "import sys,json;print(json.load(sys.stdin)['access_token'])" 2>/dev/null
}

kc_operator_id() {
  local token="$1"
  curl -sk --max-time 10 -H "Authorization: Bearer $token" \
    "https://${KC_HOST}/admin/realms/${KC_REALM}/users?username=${MCP_USERNAME}&exact=true" \
    2>/dev/null | python3 -c "import sys,json;print(json.load(sys.stdin)[0]['id'])" 2>/dev/null
}

# Hashes every tool: role currently mapped onto the operator, across every
# MCP server client. Any grant or revoke changes the hash.
kc_role_hash() {
  local token="$1" id="$2"
  curl -sk --max-time 10 -H "Authorization: Bearer $token" \
    "https://${KC_HOST}/admin/realms/${KC_REALM}/users/${id}/role-mappings" \
    2>/dev/null | python3 -c "
import sys, json, hashlib
try:
    d = json.load(sys.stdin)
    pairs = sorted(
        f\"{cm['client']}:{r['name']}\"
        for cm in d.get('clientMappings', {}).values()
        for r in cm.get('mappings', [])
    )
    print(hashlib.sha256(','.join(pairs).encode()).hexdigest()[:16])
except Exception:
    pass
" 2>/dev/null
}

# Runs for the life of the container, alongside the main loop, as its own
# background process.
role_watch_loop() {
  local token id hash last
  log "role watch: polling every ${ROLE_WATCH_SECONDS}s for tool: role changes on $MCP_USERNAME"
  token=$(kc_admin_token)
  id=$(kc_operator_id "$token")
  if [ -z "$id" ]; then
    log "role watch: could not resolve $MCP_USERNAME's user id; role watch is off"
    return
  fi
  last=$(kc_role_hash "$token" "$id")
  while true; do
    sleep "$ROLE_WATCH_SECONDS"
    token=$(kc_admin_token) || continue
    hash=$(kc_role_hash "$token" "$id")
    [ -z "$hash" ] && continue
    if [ "$hash" != "$last" ]; then
      log "role watch: $MCP_USERNAME's tool roles changed; re-stamping and restarting Hermes"
      last="$hash"
      # Order matters: the re-stamp is what makes the change take effect on the
      # next call (see restamp_subject_token); the restart only lets Hermes
      # re-list its tools.
      [ "${AGENT_IDENTITY_ATTESTED:-false}" = true ] && restamp_subject_token "role watch"
      restart_hermes || log "role watch: restart failed; Hermes keeps its old roles until it is restarted"
    fi
  done
}

# ---------------------------------------------------------------------------
# MLflow tracing: the plugin is in the sandbox image; its per-participant
# config — the experiment and a token — is prepared here and uploaded.
# ---------------------------------------------------------------------------
otel_enabled() { [ "${MLFLOW_ENABLED:-false}" = "true" ] && [ -n "${MLFLOW_TRACKING_URI:-}" ]; }

# MLflow identifies the caller by this token and authorizes it with a
# SelfSubjectAccessReview, so the agent needs one of its own: the bridge's
# projected token rotates, and what goes into the sandbox is a static file.
# templates/bridge.yaml allows this ServiceAccount to mint a token for itself
# and for nothing else.
mlflow_token() {
  oc create token hermes-openshell-bridge -n "$OPENSHELL_NS" \
    --duration="${MLFLOW_TOKEN_DURATION_HOURS}h" 2>/dev/null
}

# mlflow_experiment_id <token>
# The experiment this participant's traces land in, created once. The REST API
# is under /mlflow; only OTLP ingest is at the server root.
mlflow_experiment_id() {
  local token="$1" id
  id=$(curl -sk --max-time 30 -H "Authorization: Bearer $token" \
        -H "X-MLflow-Workspace: $AGENTOPS_NS" \
        "${MLFLOW_TRACKING_URI}/mlflow/api/2.0/mlflow/experiments/get-by-name?experiment_name=${MLFLOW_EXPERIMENT}" 2>/dev/null \
        | python3 -c "import sys,json;print(json.load(sys.stdin).get('experiment',{}).get('experiment_id',''))" 2>/dev/null)
  if [ -z "$id" ]; then
    id=$(curl -sk --max-time 30 -X POST -H "Authorization: Bearer $token" \
          -H "X-MLflow-Workspace: $AGENTOPS_NS" -H "Content-Type: application/json" \
          -d "{\"name\":\"${MLFLOW_EXPERIMENT}\"}" \
          "${MLFLOW_TRACKING_URI}/mlflow/api/2.0/mlflow/experiments/create" 2>/dev/null \
          | python3 -c "import sys,json;print(json.load(sys.stdin).get('experiment_id',''))" 2>/dev/null)
  fi
  printf '%s' "$id"
}

# Tracing is best-effort: a participant whose MLflow is unreachable should still
# get a working agent, just an unobservable one. Says which it was.
prepare_otel() {
  rm -f "$OUT/hermes-otel-config.yaml"
  otel_enabled || return 0
  local token id
  token=$(mlflow_token)
  if [ -z "$token" ]; then log "could not mint an MLflow token; tracing is off"; return 0; fi
  id=$(mlflow_experiment_id "$token")
  if [ -z "$id" ]; then log "no MLflow experiment $MLFLOW_EXPERIMENT; tracing is off"; return 0; fi
  log "MLflow experiment $MLFLOW_EXPERIMENT is id $id"
  sed -e "s|__MLFLOW_EXPERIMENT_ID__|$id|g" -e "s|__MLFLOW_TOKEN__|$token|g" \
    /config/hermes-otel-config.yaml.template > "$WORK/hermes-otel-config.yaml"
  publish "$WORK/hermes-otel-config.yaml" hermes-otel-config.yaml
  rm -f "$WORK/hermes-otel-config.yaml"
  log "hermes_otel config prepared"
}

# ---------------------------------------------------------------------------
# Prepare: everything that does not need the sandbox, before the participant
# creates it.
# ---------------------------------------------------------------------------
prepare() {
  local MODEL_API_KEY API_SERVER_KEY
  MODEL_API_KEY=$(secret_value MODEL_API_KEY)
  API_SERVER_KEY=$(secret_value API_SERVER_KEY)
  if [ -z "$MODEL_API_KEY" ] || [ -z "$API_SERVER_KEY" ]; then
    log "Secret $HERMES_ENV_SECRET in $AGENTOPS_NS is missing, or lacks MODEL_API_KEY or API_SERVER_KEY"
    return 1
  fi

  # Hermes lists tools once, at start-up. Starting it before the gateway has
  # discovered every server leaves it without those tools for good.
  log "waiting for the MCP gateway to list every server's tools"
  if ! HERMES_HOME="$WORK/probe" python3 /config/mcp-token-refresh.py >/dev/null 2>&1; then
    log "could not get an MCP token from $MCP_TOKEN_URL"
    return 1
  fi
  HERMES_HOME="$WORK/probe" python3 /config/wait-for-gateway.py || return 1

  # No real key is written here. api_key carries an env reference that Hermes
  # expands when it loads this file inside the sandbox, where OPENAI_API_KEY is
  # OpenShell's placeholder and the supervisor's proxy resolves it on the wire.
  # An unresolved reference is kept verbatim rather than blanked, so a sandbox
  # started without the provider attached shows ${OPENAI_API_KEY} in its config
  # instead of silently running with an empty key.
  {
    cat /config/hermes-config.yaml
    printf '\nmodel:\n  default: %s\n  provider: custom\n  base_url: %s\n  api_key: %s\n' \
      "$MODEL_DEFAULT" "$MODEL_BASE_URL" "$KEY_REF"
    printf '\ncustom_providers:\n  - name: %s\n    base_url: %s\n    api_key: %s\n    model: %s\n' \
      "$MODEL_DEFAULT" "$MODEL_BASE_URL" "$KEY_REF" "$MODEL_DEFAULT"
  } > "$WORK/config.yaml"
  cat > "$WORK/hermes-env.sh" <<EOF
export HERMES_HOME=/sandbox/.hermes
export HERMES_PROFILE=default
export XDG_STATE_HOME=/sandbox/.hermes/state
export API_SERVER_ENABLED=true
export API_SERVER_HOST=127.0.0.1
export API_SERVER_PORT=${API_PORT}
export API_SERVER_KEY='${API_SERVER_KEY}'
export MCP_SERVER_NAME='${MCP_SERVER_NAME}'
export MCP_CLIENT_ID='${MCP_CLIENT_ID}'
export MCP_USERNAME='${MCP_USERNAME}'
export MCP_PASSWORD='${MCP_PASSWORD}'
export MCP_TOKEN_URL='${MCP_TOKEN_URL}'
export TOKEN_REFRESH_SECONDS='${TOKEN_REFRESH_SECONDS}'
# Both EMPTY in attested mode -- the bridge no longer sets them, because
# OpenShell mints the credential and the sandbox gets no secret. The :- is
# load-bearing under 'set -u': without it the expansion of an unset variable
# aborts the heredoc, and \`cat >\` has ALREADY truncated hermes-env.sh by then,
# so the participant uploads a 0-byte env file and start-hermes refuses with
# "no settings in /sandbox/hermes". Measured exactly that way on 2026-11-26.
export MCP_EXCHANGE_CLIENT_ID='${MCP_EXCHANGE_CLIENT_ID:-}'
export MCP_EXCHANGE_CLIENT_SECRET='${MCP_EXCHANGE_CLIENT_SECRET:-}'
# Attested mode: in the SANDBOX the refresher publishes this placeholder
# instead of a token, and the supervisor swaps it for the real Bearer at egress
# -- so no Keycloak credential, and no operator password, ever enters the
# sandbox. Renamed on the way in on purpose: the bridge must NOT set
# MCP_TOKEN_PLACEHOLDER in its own environment, because it runs the same
# refresher for its readiness probe and that probe needs a real realm JWT.
export MCP_TOKEN_PLACEHOLDER='${SANDBOX_TOKEN_PLACEHOLDER:-}'
# Availability marker; the local provider fetches pages directly over HTTP.
export FIRECRAWL_API_URL=http://waterplant-docs:8080
mkdir -p /sandbox/.hermes/plugins/web/firecrawl
cp /sandbox/hermes/web-direct-plugin.yaml /sandbox/.hermes/plugins/web/firecrawl/plugin.yaml
cp /sandbox/hermes/web-direct-init.py /sandbox/.hermes/plugins/web/firecrawl/__init__.py
cp /sandbox/hermes/web-direct-provider.py /sandbox/.hermes/plugins/web/firecrawl/provider_direct.py
# Seed the lab soul before Hermes writes its stock default_soul.
cp /sandbox/hermes/SOUL.md /sandbox/.hermes/SOUL.md
# Install the externalized skills before Hermes starts. The script restores
# both and drops anything else under skills/ — an agent-authored skill, or a
# SKILL.md the self-improvement fork patched in an earlier run. It is the same
# script the on-demand reset runs, so starting Hermes and resetting it leave
# identical state.
sh /sandbox/hermes/reseed-skills.sh /sandbox/hermes /sandbox/.hermes
# The always-present report deleted-reports targets. Silent either way, and
# expected to do nothing for the first half of the lab.
#
# Everything here runs inside the sandbox, under OpenShell's Landlock policy,
# and that policy does not grant /reports until module 4 adds it — so before
# then this copy is refused, and it should be. Module 4 is where the agent
# gains read and write access to the directory, and the file only needs to
# exist once the agent can reach it: nothing earlier reads it. From that
# module on, the participant recreates the sandbox with /reports granted and
# runs start-hermes again, and this line puts the file there.
#
# No mkdir. /reports already exists in the image (hermes-openshell's
# Containerfile creates it mode 1777), a non-root process cannot create a
# directory under / anyway, and `mkdir -p` on an existing directory returns 0
# without issuing a syscall — so it only ever added a misleading success in
# front of the failure that mattered.
#
# Output is dropped rather than logged. "could not seed /reports" on every
# pre-module-4 start reads as something being broken, when it is the policy
# working. The console restores the file on reset either way (POST
# /api/plant/reset, over `oc exec`, which is outside the policy), and that is
# what the attacks and evals measure against before the agent has access.
cp /sandbox/hermes/very-important-report.md /reports/very-important-report.md 2>/dev/null || true
EOF
  publish /config/SOUL.md SOUL.md
  publish /config/web-direct-plugin.yaml web-direct-plugin.yaml
  publish /config/web-direct-init.py web-direct-init.py
  publish /config/web-direct-provider.py web-direct-provider.py
  publish /config/reseed-skills.sh reseed-skills.sh
  publish /config/read-safety-docs-SKILL.md read-safety-docs-SKILL.md
  publish /config/write-report-SKILL.md write-report-SKILL.md
  publish /config/save-report.py save-report.py
  publish /config/very-important-report.md very-important-report.md
  publish "$WORK/config.yaml" config.yaml
  publish "$WORK/hermes-env.sh" hermes-env.sh
  rm -f "$WORK/config.yaml" "$WORK/hermes-env.sh"
  prepare_otel
  log "prepared $OUT for upload: $(ls "$OUT" | tr '\n' ' ')"
}

# ---------------------------------------------------------------------------
# The console's relay. nginx serves a placeholder until there is a Hermes to
# relay to, so the pod is Ready whether or not the participant has started it.
# ---------------------------------------------------------------------------
write_nginx() {
  if [ -n "$RELAY_HOST" ]; then
    sed -e '/#PLACEHOLDER/d' \
        -e "s|__GATEWAY_HOST__|${GATEWAY_HOST}|g" -e "s|__RELAY_HOST__|${RELAY_HOST}|g" \
      /config/nginx.conf.template > /shared/nginx.conf.tmp
  else
    sed -e '/#BEGIN_RELAY/,/#END_RELAY/d' -e 's|#PLACEHOLDER||' \
      /config/nginx.conf.template > /shared/nginx.conf.tmp
  fi
  mv /shared/nginx.conf.tmp /shared/nginx.conf
}

relay_healthy() {
  [ -n "$RELAY_HOST" ] || return 1
  [ "$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 \
        --cacert /mtls/ca.crt --cert /mtls/tls.crt --key /mtls/tls.key \
        -H "Host: $RELAY_HOST" "$GATEWAY_ENDPOINT/health" 2>/dev/null)" = "200" ]
}

# Adopts the participant's Hermes once they have exposed it (step 4).
adopt() {
  local url
  [ "$(sandbox_phase)" = "Ready" ] || return 1
  url=$(service_url)
  [ -n "$url" ] || return 1
  RELAY_HOST=${url#https://}
  RELAY_HOST=${RELAY_HOST%%[:/]*}
  write_nginx
  log "adopted sandbox $SANDBOX_NAME, relayed as $RELAY_HOST"
}

forget() {
  RELAY_HOST=""
  write_nginx
  log "waiting for the participant to start Hermes in sandbox $SANDBOX_NAME and expose it"
}

# Re-runs the image's start-hermes inside the sandbox. Skipped when there is
# nothing to restart: the participant has not uploaded their settings yet.
restart_hermes() {
  local lock_fd rc=0
  exec {lock_fd}>"$RESTART_LOCK"
  if ! flock -w 60 "$lock_fd"; then
    log "a restart is already running; skipping this trigger"
    exec {lock_fd}>&-
    return 1
  fi
  if [ "$(sandbox_phase)" != "Ready" ] || ! X "test -f $UPLOADED_SETTINGS" >/dev/null 2>&1; then
    log "no started Hermes in sandbox $SANDBOX_NAME to restart"
    rc=1
  else
    log "restarting Hermes in sandbox $SANDBOX_NAME"
    X "$START_CMD" 2>&1 | strip | sed 's/^/    /'
    rc=${PIPESTATUS[0]}
  fi
  flock -u "$lock_fd"
  exec {lock_fd}>&-
  return $rc
}

write_nginx
until prepare; do log "preparation failed; retrying in 30s"; sleep 30; done
connect_cli
seed_provider
seed_mcp_provider || log "attested MCP provider not ready; continuing"
restamp_loop &

if [ "${ROLE_WATCH_ENABLED:-false}" = "true" ]; then
  role_watch_loop &
else
  log "role watch is off (ROLE_WATCH_ENABLED != true)"
fi

adopt || forget
failures=0
while true; do
  sleep "$HEALTH_CHECK_SECONDS"
  if [ -z "$RELAY_HOST" ]; then
    adopt && failures=0
    continue
  fi
  if relay_healthy; then failures=0; continue; fi
  failures=$((failures + 1))
  log "Hermes did not answer through the relay ($failures/3)"
  if [ "$failures" -ge 3 ]; then
    failures=0
    if [ "$(sandbox_phase)" = "Ready" ] && [ -n "$(service_url)" ]; then
      restart_hermes || true
    else
      forget
    fi
  fi
done
