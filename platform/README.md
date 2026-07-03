# Platform Bootstrap — One-Off Setup Runbook

Everything in this directory is for the **platform admin(s)** only —
citizen developers never touch it. Read [docs/ARCHITECTURE.md](../docs/ARCHITECTURE.md)
first if you haven't; this is the "how to actually run it" companion.

> Reminder: this repo is public. Never commit filled-in parameter files —
> only the `*.example*` variants belong in git (see `.gitignore`). There are
> no secrets anywhere in this system except one optional simulated-VM
> password; everything else is OIDC.

## The permission model this relies on (set once, in repo Settings)

1. Most people interacting with this repo only ever **fork** it — GitHub
   allows that for anyone, on a public repo, and it needs no configuration.
2. Give admins **Write** (or Admin) access to the central repo; leave
   everyone else without collaborator access. GitHub then enforces the rest
   for free: only Write+ collaborators can view/manage Actions secrets and
   variables, and only Write+ collaborators can trigger `workflow_dispatch`.
   There is nothing else to configure to satisfy "only admins can touch
   secrets or run pipelines" — it's the default behaviour for that role.
3. Create a GitHub **Environment** named `fork-provisioning` (Settings ->
   Environments -> New environment) and add your admin team as **required
   reviewers**. `provision-fork.yml` targets this environment, so even an
   admin's own trigger pauses for a second admin's sign-off before any
   Azure resource is created for a fork.
4. Branch-protect `main` on this repo (required for the OIDC trust to mean
   anything — the admin identity's federated credential is pinned to it).

## Prerequisites

- Azure subscription; a user who can create app registrations, grant
  Microsoft Graph app permissions, and hold Owner (or Contributor + User
  Access Administrator) on the subscription, to run the one local step below.
- `az` CLI ≥ 2.60, `jq`. (After the one local step, no more local `az` —
  every deployment from here on runs inside GitHub Actions.)

## 1. Bootstrap the admin identity (the one thing that runs locally, ever)

GitHub Actions cannot authenticate to Azure before an Entra app registration
and federated credential exist for it to use — something has to create that
trust anchor first, and it cannot be GitHub Actions itself. Run once:

```bash
az login
./platform/bootstrap-admin-identity.sh --org <your-org-or-username> --repo <this-repo-name>
```

It prints three values — paste them into
**Settings -> Secrets and variables -> Actions -> Variables**:

```
AZURE_CLIENT_ID
AZURE_TENANT_ID
AZURE_SUBSCRIPTION_ID
```

These are not secrets (there is no client secret — OIDC federation issues
none), but only admins can see or set them, per the permission model above.

## 2. Run the infrastructure bootstrap workflow

Actions tab -> **Bootstrap platform infrastructure** -> Run workflow.
Tick "Preview changes only" first if you want a `what-if` diff before
applying.

This runs `az deployment sub create` against `platform/bicep/main.bicep`
**inside GitHub Actions**, authenticated as the admin identity over OIDC —
no local `az` involved. It is idempotent: run it again any time to reconcile
drift or pick up a Bicep change; it will not fail because resources already
exist.

Copy the workflow's job-summary outputs into repo variables (same place as
step 1) — `provision-fork.yml` reads these:

```
ACR_ID
ACR_LOGIN_SERVER
ACA_ENVIRONMENT_ID
PLATFORM_KEY_VAULT_NAME
CERT_BINDER_ROLE_DEFINITION_ID
LOCATION                        # the region you deployed to
INTERNAL_DNS_ZONE                # matches internalDnsZoneName in your params
DNS_ZONE_RESOURCE_GROUP          # your hubRgName, e.g. rg-poc-hub
TLS_CERT_NAME                    # internal-wildcard-cert, see step 3
```

## 3. Load the one operational secret: the internal TLS certificate

The only actual secret in this entire system. Store it directly in the
shared Key Vault — never in GitHub, never in a file in this repo:

```bash
az keyvault certificate import \
  --vault-name <PLATFORM_KEY_VAULT_NAME from step 2> \
  --name internal-wildcard-cert \
  --file wildcard.pfx
```

(This one command needs `Key Vault Certificates Officer` on the vault —
grant it to yourself temporarily, then remove it. Everything else in this
runbook runs as the admin identity via GitHub Actions.)

## 4. One-time DNS handover

Your internal DNS admins add **one** conditional forwarding rule, using the
`dnsResolverInboundIp` output from step 2:

> queries for `*.<INTERNAL_DNS_ZONE>` -> `<dnsResolverInboundIp>`

Not needed for the PoC's simulated jumpbox, which resolves via the linked
private DNS zone automatically.

## 5. Onboard a developer

1. They fork this repo ("Use this template" is not used here — a real git
   **fork**, per the platform's design).
2. `notify-fork.yml` (no privileges, already active) files an issue in this
   repo so you know a fork exists.
3. Review it, then Actions tab -> **Provision a forked repo** -> Run
   workflow -> enter their `owner/repo`.
4. The `fork-provisioning` environment pauses the run for a second admin's
   approval (step 0.3 above). Once approved, it creates their resource
   group, app registration + federated credential, RBAC, and pull identity —
   all idempotently, all via OIDC, no secrets created.
5. The job summary prints a block of `gh variable set ... --repo
   owner/repo` commands. Send those to the developer; they run them from a
   checkout of **their own fork**, authenticated as themselves. That's the
   one manual hand-off in the pipeline — see
   [docs/DEVELOPER-GUIDE.md](../docs/DEVELOPER-GUIDE.md) for their side of it.
6. They push to `main`; their `deploy.yml` takes it from there.

Re-running `provision-fork.yml` for the same fork later (e.g. after a
partial failure, or to rotate the pull identity) is safe — every step is
existence-checked and reuses what's already there.

## 6. Monitoring (manual setup, run once)

- **Core quota**: schedule a check of `az containerapp env list-usages --id
  <ACA_ENVIRONMENT_ID>` (a small scheduled workflow using the admin identity
  works fine here too); alert at 80%.
- **Idle-environment early warning** (90-day whole-environment
  auto-deletion): a scheduled-query alert on the shared Log Analytics
  workspace, firing if `ContainerAppSystemLogs_CL` has had zero entries for
  60 days.
- **Budget**: thresholds are deployed by Bicep; the cost owner supplies the
  real figures in `main.parameters.jsonc`.

## 7. Smoke test

1. Fork this repo from a second GitHub account (or ask a colleague to).
2. Confirm the `notify-fork.yml` issue appears.
3. Run `provision-fork.yml`, approve it, confirm the RG/app
   registration/RBAC/identity all appear in the Azure Portal and
   `platform/state/repo-slugs.json` gets a new commit.
4. Have the fork owner run the hand-off commands and push to `main`;
   confirm `deploy.yml` goes green and prints an internal URL.
5. From the jumpbox, browse that URL; confirm the sample page loads.
6. Negative test: try deploying a container asking for 2 vCPU — confirm
   Azure Policy denies it.

## Tear-down / go-live

See [docs/GO-LIVE.md](../docs/GO-LIVE.md) for the simulated components to
remove or re-point, and [docs/KNOWN-GAPS.md](../docs/KNOWN-GAPS.md) for the
scope cuts this design deliberately makes.
