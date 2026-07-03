#!/usr/bin/env bash
# ============================================================================
# THE ONE STEP THAT CANNOT RUN INSIDE GITHUB ACTIONS.
#
# Every later step in this platform — infra-bootstrap.yml, provision-fork.yml,
# and every fork's deploy.yml — authenticates to Azure over OIDC using a
# federated credential. But a federated credential has to be attached to an
# Entra app registration BEFORE any workflow can use it, and GitHub Actions
# has no Azure identity yet to create that app registration with. Something
# has to run once, locally (or in Cloud Shell), by a human with sufficient
# Azure + Entra privilege, to bootstrap that initial trust.
#
# This script is that one thing. Run it exactly once (or when rotating the
# admin identity). Everything after this — every actual deployment — happens
# through GitHub Actions, never through a person running `az` again.
#
# It creates NO secrets. The identity it creates authenticates purely via
# OIDC federated credentials (no client secret exists to leak). It prints
# non-secret values at the end for you to paste into the central repo's
# Settings -> Secrets and variables -> Actions -> Variables tab.
# ============================================================================
set -euo pipefail

usage() {
  cat >&2 <<'EOF'
usage: bootstrap-admin-identity.sh --org <github-org-or-user> --repo <repo-name> [--app-name <name>]

  --org        GitHub organisation (or user) that owns the central repo
  --repo       Name of the central repo (this repo)
  --app-name   Entra app registration display name (default: app-citdev-admin)

Requires: az CLI logged in as a user with:
  - rights to create app registrations and grant them Microsoft Graph
    Application.ReadWrite.OwnedBy (Application Administrator or better)
  - Owner (or Contributor + User Access Administrator) on the subscription
EOF
  exit 2
}

ORG="" REPO="" APP_NAME="app-citdev-admin"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --org) ORG="$2"; shift 2 ;;
    --repo) REPO="$2"; shift 2 ;;
    --app-name) APP_NAME="$2"; shift 2 ;;
    *) usage ;;
  esac
done
[[ -n "$ORG" && -n "$REPO" ]] || usage

SUB_ID="$(az account show --query id -o tsv)"
TENANT_ID="$(az account show --query tenantId -o tsv)"

echo "==> creating app registration: $APP_NAME"
APP_ID="$(az ad app list --display-name "$APP_NAME" --query "[0].appId" -o tsv)"
if [[ -z "$APP_ID" ]]; then
  APP_ID="$(az ad app create --display-name "$APP_NAME" --query appId -o tsv)"
fi
az ad sp show --id "$APP_ID" >/dev/null 2>&1 || az ad sp create --id "$APP_ID" >/dev/null
SP_OBJECT_ID="$(az ad sp show --id "$APP_ID" --query id -o tsv)"

# ----------------------------------------------------------------------------
# Federated credentials — no client secret is ever created.
#
#   infra-bootstrap.yml runs as a plain workflow_dispatch job on `main`      ->
#     subject: repo:<org>/<repo>:ref:refs/heads/main
#   provision-fork.yml runs inside the `fork-provisioning` GitHub Environment ->
#     subject: repo:<org>/<repo>:environment:fork-provisioning
# ----------------------------------------------------------------------------
add_fic() {
  local name="$1" subject="$2"
  if az ad app federated-credential list --id "$APP_ID" --query "[?name=='${name}']" -o tsv | grep -q .; then
    echo "==> federated credential $name already exists"
    return
  fi
  echo "==> adding federated credential $name ($subject)"
  az ad app federated-credential create --id "$APP_ID" --parameters "$(cat <<JSON
{
  "name": "${name}",
  "issuer": "https://token.actions.githubusercontent.com",
  "subject": "${subject}",
  "audiences": ["api://AzureADTokenExchange"]
}
JSON
)" >/dev/null
}

add_fic "infra-bootstrap-main" "repo:${ORG}/${REPO}:ref:refs/heads/main"
add_fic "provision-fork-environment" "repo:${ORG}/${REPO}:environment:fork-provisioning"

# ----------------------------------------------------------------------------
# Subscription-scope RBAC. infra-bootstrap.yml deploys the shared hub +
# platform infra; provision-fork.yml creates per-fork resource groups, app
# registrations, and role assignments — both need broad rights up front.
# Tighten to a custom role for production (see docs/GO-LIVE.md).
# ----------------------------------------------------------------------------
echo "==> assigning Contributor + User Access Administrator at subscription scope"
az role assignment create --assignee-object-id "$SP_OBJECT_ID" --assignee-principal-type ServicePrincipal \
  --role "Contributor" --scope "/subscriptions/${SUB_ID}" >/dev/null
az role assignment create --assignee-object-id "$SP_OBJECT_ID" --assignee-principal-type ServicePrincipal \
  --role "User Access Administrator" --scope "/subscriptions/${SUB_ID}" >/dev/null

# ----------------------------------------------------------------------------
# Microsoft Graph permission: provision-fork.yml creates one Entra app
# registration + federated credential per fork.
# ----------------------------------------------------------------------------
echo "==> granting Application.ReadWrite.OwnedBy on Microsoft Graph"
GRAPH_SP_ID="$(az ad sp show --id 00000003-0000-0000-c000-000000000000 --query id -o tsv)"
ROLE_ID="$(az ad sp show --id 00000003-0000-0000-c000-000000000000 \
  --query "appRoles[?value=='Application.ReadWrite.OwnedBy'].id | [0]" -o tsv)"
az rest --method POST \
  --url "https://graph.microsoft.com/v1.0/servicePrincipals/${SP_OBJECT_ID}/appRoleAssignments" \
  --body "{\"principalId\":\"${SP_OBJECT_ID}\",\"resourceId\":\"${GRAPH_SP_ID}\",\"appRoleId\":\"${ROLE_ID}\"}" \
  >/dev/null 2>&1 || echo "    (already granted — ignoring)"

cat <<EOF

==============================================================================
Done. This is a one-time step — do not run az deployment/role commands by
hand again after this. Paste these three values into:

  ${ORG}/${REPO} -> Settings -> Secrets and variables -> Actions -> Variables

    AZURE_CLIENT_ID       = ${APP_ID}
    AZURE_TENANT_ID       = ${TENANT_ID}
    AZURE_SUBSCRIPTION_ID = ${SUB_ID}

These are not secrets (OIDC federation issues no password), but they should
still only be readable by the admins who hold Write+ access to this repo.

Next: create the "fork-provisioning" GitHub Environment (Settings ->
Environments) with required reviewers set to your admin team, then run the
infra-bootstrap.yml workflow. See platform/README.md.
==============================================================================
EOF
