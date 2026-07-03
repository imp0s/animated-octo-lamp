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

The entire pipeline — bootstrap, per-fork provisioning, and every fork's own
deploy — is built on **OIDC federation** and runs **inside GitHub Actions**.
Every value any workflow needs is a non-secret GitHub Actions *variable*:

- The central repo's own **admin identity** (one Entra app registration,
  created once — see below) has two federated credentials: one trusting
  `repo:<org>/<central-repo>:ref:refs/heads/main` (used by
  `infra-bootstrap.yml`) and one trusting
  `repo:<org>/<central-repo>:environment:fork-provisioning` (used by
  `provision-fork.yml`, so the token is only issued once that environment's
  required reviewers have approved the run).
- Each **fork** gets its own Entra app registration with a federated
  credential trusting exactly one subject:
  `repo:<fork-owner>/<fork-name>:ref:refs/heads/main`. GitHub's OIDC token
  is exchanged directly for an Azure token at run time. There is **no
  client secret to steal, leak or rotate**, for the admin identity or any
  fork's identity — deploys from any other repo or branch simply cannot
  obtain a token.
- Container apps pull images with a **managed identity** (`AcrPull`), not
  registry passwords. The ACR admin user is disabled.

Because federation is pinned to `refs/heads/main`, protect `main` in the
central repo and tell developers to protect it in their forks — that branch
*is* the deployment trust boundary, for both the admin identity and every
fork's identity.

## Who can touch what (GitHub's own permission model, not custom code)

- **Anyone** can fork the repo (required — it's public) and read its files.
- **Only Write+ collaborators** (admins) on the central repo can view or set
  its secrets/variables, or trigger any of its workflows. This is a GitHub
  default for the Read role, not something built for this platform.
- **`provision-fork.yml` additionally requires approval** from a required
  reviewer on the `fork-provisioning` GitHub Environment before the job
  runs — so provisioning a fork always takes two admins' say-so, even though
  triggering the workflow only requires one.
- Each fork owner controls their own fork's secrets/variables/workflows via
  their own GitHub permissions on their own repo — the central repo cannot
  reach in and change anything there, which is precisely why the platform
  hands them commands to run themselves rather than writing for them.

## Where every secret lives

There is exactly **one** operational secret in the whole system: the
internal-CA TLS certificate, held in the shared **Key Vault** (RBAC
authorisation mode, soft delete + purge protection on).

| Secret (Key Vault name) | Purpose | Read by |
|---|---|---|
| `internal-wildcard-cert` (certificate) | Internal-CA TLS cert bound to app hostnames | Each fork's own CI identity (scoped to this secret only) |

Everything else that looks like configuration — tenant ID, subscription ID,
resource IDs, slugs — is a GitHub Actions **variable**, not a secret, and is
never treated as one.

## How the secret is protected

- **RBAC, least privilege, narrow scope.** The vault uses Azure RBAC (no
  access policies). Each fork's CI identity gets `Key Vault Secrets User`
  scoped to **the TLS cert secret only** — it cannot enumerate or read
  anything else in the vault. Humans get nothing by default.
- **No secret ever transits GitHub.** Each fork's `deploy.yml` fetches the
  cert PFX directly from Key Vault over an OIDC-authenticated session onto
  the runner's ephemeral disk, uses it, and the runner is destroyed.
- **Auditability**: enable Key Vault diagnostic logging to the shared Log
  Analytics workspace so every secret read is attributable to an identity.

## How to retrieve or rotate the secret (authorised operators)

Grant yourself (via PIM/temporary assignment, ideally) `Key Vault
Certificates Officer` on the vault, then:

```bash
az keyvault certificate import --vault-name <vault-name> \
  --name internal-wildcard-cert --file wildcard.pfx
```

Consumers always read the latest version, so rotation needs no other
workflow or config change — just import the renewed cert under the same
name.

## Per-fork blast radius

Each fork's CI identity holds, in total:

| Role | Scope |
|---|---|
| Contributor | `rg-<prefix>-<slug>` — its own resource group **only** |
| AcrPush | Shared registry (push; images namespaced by slug) |
| Key Vault Secrets User | The TLS cert secret only |
| Private DNS Zone Contributor | The internal app zone only |
| Certificate Binder (custom role) | The shared CAE — cert upload/read + join only |

A compromised fork can therefore trash its own resource group and its DNS
records, push images, and read one certificate — it cannot touch other
forks' resource groups, the platform network, the vault at large, or the
subscription. (It *can* call other forks' containers over the flat internal
network — a known, accepted gap in this base build; see
[KNOWN-GAPS.md](KNOWN-GAPS.md).)

## The admin identity is the most privileged component

Its Entra app registration holds **Contributor + User Access Administrator
at subscription scope** and Graph `Application.ReadWrite.OwnedBy` — because
`provision-fork.yml` needs to create resource groups, app registrations, and
role assignments for arbitrary forks. Mitigations:

- It has **no client secret** — federated credentials only, scoped to two
  exact subjects (this repo's `main` branch, and this repo's
  `fork-provisioning` environment). It cannot be used from anywhere else.
- `provision-fork.yml` verifies the target's `parent.full_name` really is
  this repo before doing anything, and every Azure operation it performs is
  scoped to a fresh `rg-<prefix>-<slug>` plus a handful of least-privilege
  role assignments — never broader.
- Provisioning a fork requires a **second admin's approval** via the
  `fork-provisioning` GitHub Environment.
- Harden further in production: replace Contributor/UAA with a custom role
  limited to RG create + the five role IDs `provision_fork.sh` assigns, and
  alert on the admin identity's activity in the Azure activity log.
