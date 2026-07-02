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
| **A citizen developer** building an app: create your repo from this template, edit `docker-compose.yml`, push to `main`, get an internal URL. | [docs/DEVELOPER-GUIDE.md](docs/DEVELOPER-GUIDE.md) |
| **The platform team** standing the environment up (one-off) | [platform/README.md](platform/README.md) |

## What a developer gets

1. Create a repo from this template (org members only).
2. Automation provisions everything within a few minutes — a dedicated Azure
   resource group, an OIDC identity scoped to that group only, and the
   GitHub Actions **variables** (never secrets) your workflow needs.
3. Push to `main`. The included workflow builds your containers, deploys them
   to the shared ACA environment and prints your app's internal URL in the
   job summary: `https://<repo-slug>-<service>.<internal-dns-zone>`.

Your app is reachable **from the internal network only** — there is no public
endpoint anywhere on this platform.

## Repository layout

```
docker-compose.yml        Sample two-service app + the platform compose contract
frontend/  backend/       Replace these with your own services
.github/workflows/
  deploy.yml              Build -> push -> deploy -> bind internal domain
scripts/
  rewrite_compose.py      Renames services to <slug>-<service>, swaps builds for images
  bind_domain.sh          Cert + custom internal hostname + private DNS record
platform/                 ONE-OFF bootstrap (platform team only — ignore as a developer)
  bicep/                  Hub + platform + policy + provisioner infrastructure
  provisioner/            Azure Function that provisions each new repo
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
