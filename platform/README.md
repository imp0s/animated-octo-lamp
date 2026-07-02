# Platform Bootstrap — One-Off Setup Runbook

Everything in this directory is for the **platform team only** and is run
**once per tenant**. Citizen developers never touch it.

> Reminder: this repo is public. Copy `*.example*` files before filling in
> real values — the filled-in copies are gitignored. Secrets go **only**
> into Key Vault, never into files, app settings source, or GitHub.

## Prerequisites

- Azure subscription in the target tenant; you hold **Owner** (role
  assignments are created) and can grant **Microsoft Graph app permissions**
  (Privileged Role Administrator / Global Administrator for step 5).
- GitHub **organisation owner** (creates the GitHub App and org webhook).
- Tooling: `az` CLI ≥ 2.60 (with Bicep), Azure Functions Core Tools v4,
  `openssl`.

## 1. Deploy the infrastructure

```bash
cd platform/bicep
cp main.parameters.example.jsonc main.parameters.jsonc   # fill in YOUR values
az deployment sub create \
  --name citdev-bootstrap \
  --location <region> \
  --template-file main.bicep \
  --parameters main.parameters.jsonc \
  --parameters jumpboxAdminPassword='<prompted-or-generated, do not save>'
```

Note the outputs — you need them below:
`keyVaultName`, `acrLoginServer`, `caeId`, `caeStaticIp`,
`dnsResolverInboundIp`, `provisionerFunctionName`, `provisionerPrincipalId`.

This creates: hub VNet + firewall + Private DNS Resolver + internal DNS zone
+ Log Analytics (+ simulated jumpbox/Bastion), platform VNet + shared CAE +
ACR + Key Vault + budget, quota policies, the custom cert-binder role, and
the provisioner Function App shell with Contributor/UAA at subscription
scope.

## 2. Create the GitHub App (org authentication for the provisioner)

GitHub org → Settings → Developer settings → GitHub Apps → New:

- Permissions: **Repository → Variables: Read and write**, Metadata: read.
  Nothing else. No webhook on the App itself (the org webhook is separate).
- Install the App on the organisation (all repositories, or at least repos
  created from the template).
- Record the **App ID** and the **Installation ID** (from the installation
  page URL), and generate a **private key** (`.pem` download).

## 3. Store the secrets in Key Vault (the only place they ever live)

```bash
KV=<keyVaultName output>

# Webhook HMAC secret — generate, store, and keep for step 6 only
WEBHOOK_SECRET=$(openssl rand -hex 32)
az keyvault secret set --vault-name "$KV" --name github-webhook-secret --value "$WEBHOOK_SECRET"

# GitHub App private key
az keyvault secret set --vault-name "$KV" --name github-app-private-key --file <downloaded>.pem
rm <downloaded>.pem   # the Vault copy is now the only copy

# Internal-CA TLS certificate for app hostnames (wildcard for the app zone)
az keyvault certificate import --vault-name "$KV" --name internal-wildcard-cert --file wildcard.pfx
```

You need `Key Vault Secrets Officer` / `Certificates Officer` on the vault
to do this (grant temporarily, remove after). Retrieval procedures and the
full protection model are in [docs/SECURITY.md](../docs/SECURITY.md).

## 4. Configure and publish the provisioner function

```bash
FUNC=<provisionerFunctionName output>
az functionapp config appsettings set -g rg-poc-platform -n "$FUNC" --settings \
  ALLOWED_TEMPLATE_REPOS='<org>/<this-template-repo>' \
  GITHUB_APP_ID='<app id>' \
  GITHUB_INSTALLATION_ID='<installation id>' \
  APP_PREFIX='<your naming prefix, e.g. citapp>'

cd platform/provisioner
func azure functionapp publish "$FUNC" --python
```

## 5. Grant the function Microsoft Graph permission (manual — Bicep cannot)

The function creates app registrations, so its managed identity needs
**`Application.ReadWrite.OwnedBy`** (app role) on Microsoft Graph:

```bash
MI_ID=<provisionerPrincipalId output>
GRAPH_SP=$(az ad sp show --id 00000003-0000-0000-c000-000000000000 --query id -o tsv)
ROLE_ID=$(az ad sp show --id 00000003-0000-0000-c000-000000000000 \
  --query "appRoles[?value=='Application.ReadWrite.OwnedBy'].id | [0]" -o tsv)
az rest --method POST \
  --url "https://graph.microsoft.com/v1.0/servicePrincipals/$MI_ID/appRoleAssignments" \
  --body "{\"principalId\":\"$MI_ID\",\"resourceId\":\"$GRAPH_SP\",\"appRoleId\":\"$ROLE_ID\"}"
```

## 6. Create the org webhook

GitHub org → Settings → Webhooks → Add:

- Payload URL: `https://<function-host>/api/github/webhook`
- Content type: `application/json`
- Secret: the `WEBHOOK_SECRET` from step 3 (paste, then discard your copy)
- Events: **Repositories** only.

## 7. Mark this repo as a template + protect main

- Repo Settings → check **Template repository**.
- Confirm `ALLOWED_TEMPLATE_REPOS` (step 4) matches its `org/name` exactly.
- Branch-protect `main` on the template **and require it on app repos** —
  the OIDC trust is pinned to `main`, so that branch is the deploy boundary.

## 8. One-time DNS handover (the only ask of the firm's DNS team, ever)

Internal DNS admins add **one conditional forwarding rule**:

> queries for `*.<internal app zone>` → `<dnsResolverInboundIp output>`

During the PoC (no corp network) this is unnecessary — the jumpbox resolves
via the linked private DNS zone automatically.

## 9. Monitoring (manual setup)

- **Core quota**: check `az containerapp env list-usages --id <caeId>` on a
  schedule (Logic App / scheduled function); alert at **80%**.
- **Idle-environment early warning** (90-day zero-activity auto-delete):
  scheduled-query alert on the shared Log Analytics workspace — fire if
  `ContainerAppSystemLogs_CL` has no entries for **60 days**.
- **Budget**: thresholds deployed in Bicep; cost owner supplies real figures.
- Wire ACA environment + firewall diagnostics into `law-poc-shared`.

## 10. Smoke test

1. Create a new repo from the template.
2. Watch the function logs (`func azure functionapp logstream` or App
   Insights); confirm RG, app registration and repo **variables** appear.
3. Push a trivial commit to `main`; the deploy workflow should go green and
   print the internal URL in the job summary.
4. From the jumpbox (Bastion), browse `https://<slug>-frontend.<zone>` —
   expect the sample page with a successful backend call.
5. Negative tests: a repo **not** from the template gets nothing; a deploy
   requesting 2 vCPU is denied by policy.

## Tear-down / go-live

See [docs/GO-LIVE.md](../docs/GO-LIVE.md) for the simulated components that
must be removed or re-pointed, and the security tightening (private runners,
ACR/KV public access off, provisioner role reduction) that goes with it.
