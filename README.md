# ACA Citizen Development Platform — Template Repository

A template repository for running citizen-developer applications on a shared
**Azure Container Apps** (ACA) environment, plus the one-off bootstrap needed
to stand the platform up in a fresh Azure tenant.

> **This repository is public. It contains no secrets, no credentials, no
> organisation names, no internal hostnames and no tenant/subscription
> identifiers — and contributions must keep it that way.** All secret
> material lives exclusively in Azure Key Vault; all CI authentication is
> OIDC federation. See [docs/SECURITY.md](docs/SECURITY.md).

## Two audiences

| You are… | Start here |
|---|---|
| **A citizen developer** building an app: **fork** this repo, edit `docker-compose.yml`, wait to be provisioned, push to `main`, get an internal URL. | [docs/DEVELOPER-GUIDE.md](docs/DEVELOPER-GUIDE.md) |
| **A platform admin** standing the environment up and onboarding forks | [platform/README.md](platform/README.md) |

## Who can do what (all enforced by GitHub itself)

- **Anyone** can fork this repo (it's public — GitHub doesn't allow
  restricting forking on public repos) and read its contents.
- **Only admins** (Write+ collaborators on this repo) can view or set its
  secrets/variables, and only they can trigger its GitHub Actions workflows
  — that's a GitHub permission default, not custom logic.
- Provisioning a new fork additionally requires a **second admin's approval**
  via a GitHub Environment (`fork-provisioning`) before any Azure resource
  is created for it.

## What a developer gets

1. **Fork** this repo.
2. An admin reviews the fork and runs the `provision-fork.yml` workflow
   **in this (central) repo** — approved by a second admin — which creates a
   dedicated Azure resource group, an OIDC identity scoped to that group
   only, and prints a block of `gh variable set` commands.
3. The developer runs those commands **against their own fork** — the one
   manual hand-off step; everything else is automated.
4. Push to `main`. The included workflow builds your containers, deploys
   them to the shared ACA environment and prints your app's internal URL in
   the job summary: `https://<repo-slug>-<service>.<internal-dns-zone>`.

Your app is reachable **from the internal network only** — there is no public
endpoint anywhere on this platform. **All deployment — bootstrap, per-fork
provisioning, and app deploys — runs inside GitHub Actions.** The only step
that ever touches a local `az` CLI is the single one-time creation of the
platform's admin identity (`platform/bootstrap-admin-identity.sh`), because
nothing can authenticate to Azure over OIDC before that identity exists.

## Repository layout

```
docker-compose.yml        Sample two-service app + the platform compose contract
frontend/  backend/       Replace these with your own services
.github/workflows/
  deploy.yml              [runs in every FORK] build -> push -> deploy -> bind internal domain
  infra-bootstrap.yml     [runs HERE, admin-only] deploy/reconcile the shared hub+platform infra
  provision-fork.yml      [runs HERE, admin-only + approval] provision one forked repo
  notify-fork.yml         [runs HERE, no privileges] files an issue when someone forks
scripts/
  rewrite_compose.py      Renames services to <slug>-<service>, swaps builds for images
  bind_domain.sh          Cert + custom internal hostname + private DNS record
  provision_fork.sh       Per-fork RG + app registration + RBAC + pull identity (used by provision-fork.yml)
platform/                 ONE-OFF bootstrap + fork onboarding (admin only — ignore as a developer)
  bootstrap-admin-identity.sh  The one step that runs locally, ever (see below)
  bicep/                  Hub + platform + policy infrastructure
  state/repo-slugs.json   Fork -> slug mapping, maintained by provision-fork.yml commits
docs/
  DEVELOPER-GUIDE.md      How to fork, build, deploy, debug
  ARCHITECTURE.md         Topology, naming conventions, traffic flows
  SECURITY.md             Secrets model, RBAC, how to retrieve protected material
  GO-LIVE.md              Simulated-hub pieces to re-point for production
  KNOWN-GAPS.md           Deliberate scope cuts — read before assuming a control exists
```

## Platform contract (the short version)

- Cross-service addresses come **from environment variables**, never
  hardcoded — declare them in `x-azure-service-refs`.
- Exactly **one** service carries the label `x-azure-expose=true`; it gets
  the internal hostname + TLS cert. Everything else is sibling-only.
- Per-container caps enforced by policy: **0.5 vCPU, 1 Gi memory,
  5 max replicas** (exceptions via the platform team).
- No Azure Files-backed compose `volumes:`.
- **No secrets in the repo, in code, in images or in GitHub — ever.**

## Important scope note

Cross-repo **network isolation is deliberately out of scope** for this base
build: all deployed containers share one environment and one flat internal
DNS namespace, and any container can call any other by name. Do not deploy
anything here that assumes otherwise. See
[docs/KNOWN-GAPS.md](docs/KNOWN-GAPS.md).
