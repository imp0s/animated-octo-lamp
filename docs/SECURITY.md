# Security Model

## Ground rules for this (public) repository

1. **No secrets of any kind** — no keys, tokens, passwords, connection
   strings, certificates, `.env` files or "temporary" test credentials.
2. **No organisation-identifying material** — no company names, internal
   hostnames, real tenant/subscription/resource IDs, employee names or email
   addresses. All examples use `example.com` placeholders.
3. Parameter files with real values (`main.parameters.jsonc`,
   `local.settings.json`) are gitignored — commit only the `.example`
   variants with placeholders.
4. If a secret is ever committed, treat it as **compromised immediately**:
   rotate it at the source first, then scrub history. Deleting the commit is
   not sufficient.

## Design: there are no CI secrets, anywhere

The entire pipeline is built on **OIDC federation**. Every value the deploy
workflow needs is a non-secret GitHub Actions *variable*:

- Each repo gets an Entra app registration with a **federated credential**
  trusting exactly one subject: `repo:<org>/<repo>:ref:refs/heads/main`.
  GitHub's OIDC token is exchanged directly for an Azure token at run time.
  There is **no client secret to steal, leak or rotate** — deploys from any
  other repo or branch cannot obtain a token at all.
- Container apps pull images with a **managed identity** (`AcrPull`), not
  registry passwords. The ACR admin user is disabled.
- The provisioner function talks to Azure/Graph with its **system-assigned
  managed identity** and to GitHub as a **GitHub App** whose private key it
  reads from Key Vault at run time.

Because federation is pinned to `refs/heads/main`, protect `main` in every
app repo: require pull requests, block force-pushes. That branch *is* the
deployment trust boundary.

## Where every secret lives

All secret material exists in exactly one place: the shared **Key Vault**
(RBAC authorisation mode, soft delete + purge protection on).

| Secret (Key Vault name) | Purpose | Read by |
|---|---|---|
| `internal-wildcard-cert` (certificate) | Internal-CA TLS cert bound to app hostnames | Per-repo CI identities (scoped to this secret only) |
| `github-webhook-secret` | HMAC validation of the org webhook | Provisioner function only |
| `github-app-private-key` | GitHub App auth for writing repo variables | Provisioner function only |

Nothing else is a secret. Repo variables (tenant ID, subscription ID,
resource IDs, slugs) are configuration, not credentials — but keep app repos
org-internal so they aren't broadcast.

## How the secrets are protected

- **RBAC, least privilege, narrow scope.** The vault uses Azure RBAC (no
  access policies). Per-repo CI identities get `Key Vault Secrets User`
  scoped to **the TLS cert secret only** — they cannot enumerate or read
  anything else in the vault. The provisioner's identity has
  `Key Vault Secrets User` at vault scope; humans get nothing by default.
- **No secret ever transits GitHub.** The provisioner writes only variables;
  the workflow fetches the cert PFX directly from Key Vault over an
  OIDC-authenticated session onto the runner's ephemeral disk, uses it, and
  the runner is destroyed.
- **Key Vault references** feed the two provisioner secrets into the
  function as app settings — the values never appear in Bicep, source, or
  deployment logs.
- **Auditability**: enable Key Vault diagnostic logging to the shared Log
  Analytics workspace so every secret read is attributable to an identity.

## How to retrieve a secret (authorised operators)

Grant yourself (via PIM/temporary assignment, ideally) `Key Vault Secrets
User` on the specific secret, then:

```bash
# Read a secret value
az keyvault secret show --vault-name <vault-name> --name github-webhook-secret --query value -o tsv

# Download the TLS cert as PFX (stored base64 in the secret endpoint)
az keyvault secret show --vault-name <vault-name> --name internal-wildcard-cert \
  --query value -o tsv | base64 -d > cert.pfx
```

To rotate: write a new version (`az keyvault secret set` /
`az keyvault certificate import`) — consumers always read the latest
version, so rotation needs no config change. For the webhook secret, update
the GitHub org webhook to match in the same change window.

## Per-repo blast radius

Each repo's CI identity holds, in total:

| Role | Scope |
|---|---|
| Contributor | `rg-<prefix>-<slug>` — its own resource group **only** |
| AcrPush | Shared registry (push; images namespaced by slug) |
| Key Vault Secrets User | The TLS cert secret only |
| Private DNS Zone Contributor | The internal app zone only |
| Certificate Binder (custom role) | The shared CAE — cert upload/read + join only |

A compromised app repo can therefore trash its own resource group and its
DNS records, push images, and read one certificate — it cannot touch other
repos' resource groups, the platform network, the vault at large, or the
subscription. (It *can* call other repos' containers over the flat internal
network — a known, accepted gap in this base build; see
[KNOWN-GAPS.md](KNOWN-GAPS.md).)

## The provisioner is the most privileged component

Its managed identity holds **Contributor + User Access Administrator at
subscription scope** and Graph `Application.ReadWrite.OwnedBy`. Mitigations:

- It accepts only HMAC-signed webhooks (secret in Key Vault) and acts only
  on `repository created` events whose template is on the allow-list.
- It creates app registrations it owns, with federated credentials only —
  it can never mint client secrets for them.
- Harden further in production: replace Contributor/UAA with a custom role
  limited to RG create + the five role IDs it assigns, add IP restrictions
  so only GitHub webhook ranges reach it, and alert on its activity in the
  activity log.
