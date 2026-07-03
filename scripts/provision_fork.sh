#!/usr/bin/env bash
# Provisions the Azure side of one forked repo: resource group, Entra app
# registration + OIDC federated credential, least-privilege RBAC, and an
# AcrPull managed identity for the fork's containers to pull images with.
#
# Runs inside .github/workflows/provision-fork.yml as the admin identity
# (OIDC). Every step is existence-checked first, so re-running for the same
# fork after a partial failure just finishes what's missing.
#
# Required env: FORK, APP_PREFIX, SUB_ID, TENANT_ID, ACR_ID, ACR_LOGIN_SERVER,
# ACA_ENVIRONMENT_ID, PLATFORM_KEY_VAULT_NAME, TLS_CERT_NAME,
# INTERNAL_DNS_ZONE, DNS_ZONE_RESOURCE_GROUP, CERT_BINDER_ROLE_DEFINITION_ID,
# LOCATION, REPO_ID (numeric GitHub repo id of the fork, set by the workflow).
set -euo pipefail

for v in FORK APP_PREFIX SUB_ID TENANT_ID ACR_ID ACR_LOGIN_SERVER ACA_ENVIRONMENT_ID \
         PLATFORM_KEY_VAULT_NAME TLS_CERT_NAME INTERNAL_DNS_ZONE DNS_ZONE_RESOURCE_GROUP \
         CERT_BINDER_ROLE_DEFINITION_ID LOCATION REPO_ID; do
  [[ -n "${!v:-}" ]] || { echo "::error::missing required env var $v" >&2; exit 1; }
done

ROLE_CONTRIBUTOR="b24988ac-6180-42a0-ab88-20f7382dd24c"
ROLE_ACR_PUSH="8311e382-0749-4cb8-b61a-304f252e45ec"
ROLE_ACR_PULL="7f951dda-4ed3-4680-a7ca-43fe172d538d"
ROLE_KV_SECRETS_USER="4633458b-17de-408a-b874-0445c86b69e6"
ROLE_PRIVATE_DNS_CONTRIBUTOR="b12aa53e-6015-4669-85d0-8515ebb3ae7f"

# ---------------------------------------------------------------------------
# Slug: first 10 hex chars of SHA-256(repo id). Container App names must
# start with a letter — if the hash starts with a digit, prefix with 'a' and
# keep the length at 10 (matches scripts/rewrite_compose.py's rule).
# ---------------------------------------------------------------------------
RAW_SLUG=$(printf '%s' "$REPO_ID" | sha256sum | cut -c1-10)
if [[ "${RAW_SLUG:0:1}" =~ [0-9] ]]; then
  SLUG="a${RAW_SLUG:0:9}"
else
  SLUG="$RAW_SLUG"
fi
echo "==> ${FORK} -> slug ${SLUG}"

RG_NAME="rg-${APP_PREFIX}-${SLUG}"
APP_DISPLAY_NAME="app-${APP_PREFIX}-${SLUG}"
IDENTITY_NAME="id-${APP_PREFIX}-${SLUG}"

# ---------------------------------------------------------------------------
# Idempotent role assignment: skip if it already exists; retry briefly if
# the principal hasn't finished replicating through Entra yet.
# ---------------------------------------------------------------------------
assign_role() {
  local scope="$1" principal_id="$2" role="$3"
  if az role assignment list --assignee-object-id "$principal_id" --scope "$scope" \
      --query "[?roleDefinitionId=='${role}' || roleDefinitionId=='/subscriptions/${SUB_ID}/providers/Microsoft.Authorization/roleDefinitions/${role}'] | [0].id" \
      -o tsv 2>/dev/null | grep -q .; then
    echo "    role already assigned: ${role##*/} @ ${scope}"
    return
  fi
  local role_arg="$role"
  [[ "$role" != /* ]] && role_arg="/subscriptions/${SUB_ID}/providers/Microsoft.Authorization/roleDefinitions/${role}"
  for attempt in 1 2 3 4 5 6; do
    if az role assignment create --assignee-object-id "$principal_id" \
        --assignee-principal-type ServicePrincipal --role "$role_arg" --scope "$scope" -o none 2>/tmp/role_err; then
      echo "    assigned: ${role_arg##*/} @ ${scope}"
      return
    fi
    if grep -qi "PrincipalNotFound\|does not exist" /tmp/role_err; then
      sleep $((attempt * 2))
      continue
    fi
    cat /tmp/role_err >&2
    exit 1
  done
  echo "::error::role assignment never succeeded: ${role_arg} @ ${scope}" >&2
  exit 1
}

# 1. Resource group — no VNet/subnet, per the platform's isolation model.
echo "==> resource group ${RG_NAME}"
az group create -n "$RG_NAME" -l "$LOCATION" \
  --tags "github-repo=${FORK}" "repo-slug=${SLUG}" "managed-by=provision-fork.yml" -o none

# 2. App registration + federated credential (main branch only) + SP.
echo "==> app registration ${APP_DISPLAY_NAME}"
APP_ID=$(az ad app list --display-name "$APP_DISPLAY_NAME" --query "[0].appId" -o tsv)
if [[ -z "$APP_ID" ]]; then
  APP_ID=$(az ad app create --display-name "$APP_DISPLAY_NAME" --query appId -o tsv)
fi
az ad sp show --id "$APP_ID" -o none 2>/dev/null || az ad sp create --id "$APP_ID" -o none
SP_OBJECT_ID=$(az ad sp show --id "$APP_ID" --query id -o tsv)

if ! az ad app federated-credential list --id "$APP_ID" --query "[?name=='github-main']" -o tsv | grep -q .; then
  az ad app federated-credential create --id "$APP_ID" --parameters "$(cat <<JSON
{
  "name": "github-main",
  "issuer": "https://token.actions.githubusercontent.com",
  "subject": "repo:${FORK}:ref:refs/heads/main",
  "audiences": ["api://AzureADTokenExchange"]
}
JSON
)" -o none
fi

# 3. Least-privilege RBAC for the fork's own CI identity.
KV_ID=$(az keyvault show --name "$PLATFORM_KEY_VAULT_NAME" --query id -o tsv)
DNS_ZONE_ID="/subscriptions/${SUB_ID}/resourceGroups/${DNS_ZONE_RESOURCE_GROUP}/providers/Microsoft.Network/privateDnsZones/${INTERNAL_DNS_ZONE}"

assign_role "/subscriptions/${SUB_ID}/resourceGroups/${RG_NAME}" "$SP_OBJECT_ID" "$ROLE_CONTRIBUTOR"
assign_role "$ACR_ID" "$SP_OBJECT_ID" "$ROLE_ACR_PUSH"
assign_role "${KV_ID}/secrets/${TLS_CERT_NAME}" "$SP_OBJECT_ID" "$ROLE_KV_SECRETS_USER"
assign_role "$DNS_ZONE_ID" "$SP_OBJECT_ID" "$ROLE_PRIVATE_DNS_CONTRIBUTOR"
assign_role "$ACA_ENVIRONMENT_ID" "$SP_OBJECT_ID" "$CERT_BINDER_ROLE_DEFINITION_ID"

# 4. Pull identity the fork's container apps use to pull from ACR.
echo "==> pull identity ${IDENTITY_NAME}"
az identity create -g "$RG_NAME" -n "$IDENTITY_NAME" -l "$LOCATION" -o none
IDENTITY_ID=$(az identity show -g "$RG_NAME" -n "$IDENTITY_NAME" --query id -o tsv)
IDENTITY_PRINCIPAL_ID=$(az identity show -g "$RG_NAME" -n "$IDENTITY_NAME" --query principalId -o tsv)
assign_role "$ACR_ID" "$IDENTITY_PRINCIPAL_ID" "$ROLE_ACR_PULL"

# ---------------------------------------------------------------------------
# State file: { fork_full_name -> slug/rg/repo_id } for idempotent re-runs
# and reverse lookup during support/debugging. Committed to THIS repo by the
# calling workflow — no separate Azure state store needed.
# ---------------------------------------------------------------------------
STATE_FILE="platform/state/repo-slugs.json"
mkdir -p "$(dirname "$STATE_FILE")"
[[ -f "$STATE_FILE" ]] || echo '{}' > "$STATE_FILE"
TMP_STATE=$(mktemp)
jq --arg fork "$FORK" --arg slug "$SLUG" --arg rg "$RG_NAME" --arg repoId "$REPO_ID" \
   --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
   '.[$fork] = {slug: $slug, resource_group: $rg, repo_id: $repoId, provisioned_at: $at}' \
   "$STATE_FILE" > "$TMP_STATE"
mv "$TMP_STATE" "$STATE_FILE"

# ---------------------------------------------------------------------------
# Hand-off: the fork owner runs these themselves, against their own fork.
# Nothing here is a secret (OIDC federation; no client secret was created).
# ---------------------------------------------------------------------------
cat > "$RUNNER_TEMP/fork-variables.sh" <<EOF
gh variable set AZURE_CLIENT_ID --repo ${FORK} --body "${APP_ID}"
gh variable set AZURE_TENANT_ID --repo ${FORK} --body "${TENANT_ID}"
gh variable set AZURE_SUBSCRIPTION_ID --repo ${FORK} --body "${SUB_ID}"
gh variable set AZURE_RESOURCE_GROUP --repo ${FORK} --body "${RG_NAME}"
gh variable set ACR_LOGIN_SERVER --repo ${FORK} --body "${ACR_LOGIN_SERVER}"
gh variable set ACA_ENVIRONMENT_ID --repo ${FORK} --body "${ACA_ENVIRONMENT_ID}"
gh variable set REPO_SLUG --repo ${FORK} --body "${SLUG}"
gh variable set ACR_PULL_IDENTITY_ID --repo ${FORK} --body "${IDENTITY_ID}"
gh variable set PLATFORM_KEY_VAULT_NAME --repo ${FORK} --body "${PLATFORM_KEY_VAULT_NAME}"
gh variable set TLS_CERT_NAME --repo ${FORK} --body "${TLS_CERT_NAME}"
gh variable set INTERNAL_DNS_ZONE --repo ${FORK} --body "${INTERNAL_DNS_ZONE}"
gh variable set DNS_ZONE_RESOURCE_GROUP --repo ${FORK} --body "${DNS_ZONE_RESOURCE_GROUP}"
EOF

echo "==> done. Hand-off commands written for the job summary."
