# Developer Guide

How to build and run your app on the shared Azure Container Apps platform.

## 1. Fork the repository

Click **Fork** on the central repo. That's it on your end for now — this
platform provisions forks on request, not automatically:

1. GitHub notifies the platform admins that you forked it (a zero-privilege
   workflow in the central repo files a tracking issue there).
2. Let an admin know you'd like to be onboarded, if they haven't already
   noticed. An admin reviews your fork, then runs the central repo's
   **`provision-fork.yml`** workflow against it — that run requires a second
   admin's approval before it touches Azure (defence in depth for a platform
   that provisions cloud resources for public forks).
3. That workflow's job summary contains a block of `gh variable set ...`
   commands. **The admin sends you those commands** — run them yourself,
   from a checkout of **your own fork**, authenticated as yourself
   (`gh auth login`). This is the one manual step in the whole pipeline: no
   automation can write into your fork on your behalf (GitHub gives the
   central repo no access to it), and nothing here is a secret to be
   nervous about pasting — there's no password anywhere in this flow, only
   OIDC federation identifiers.

**Do not run the deploy workflow until you've set those variables.** It
fails fast with a clear message if they're missing.

## 2. The variables you'll set

All of these are **variables, not secrets** — there is deliberately not a
single secret in your repository or its GitHub settings. Set them at
Settings → Secrets and variables → Actions → *Variables* tab, or via the
`gh variable set` commands your admin gave you.

| Variable | What it is |
|---|---|
| `AZURE_CLIENT_ID` | App registration your workflow logs in as (OIDC — no password exists) |
| `AZURE_TENANT_ID` | Entra tenant |
| `AZURE_SUBSCRIPTION_ID` | Subscription hosting the platform |
| `AZURE_RESOURCE_GROUP` | **Your** resource group — the only place your CI can write |
| `ACR_LOGIN_SERVER` | Shared container registry (you can push only under your own slug path) |
| `ACA_ENVIRONMENT_ID` | Shared Container Apps environment your apps deploy into |
| `REPO_SLUG` | Your repo's 10-char identifier; prefixes every resource name |
| `ACR_PULL_IDENTITY_ID` | Managed identity your containers use to pull images |
| `PLATFORM_KEY_VAULT_NAME` | Shared vault holding the internal TLS certificate |
| `TLS_CERT_NAME` | Name of that certificate |
| `INTERNAL_DNS_ZONE` | Internal DNS suffix your app's hostname lives under |
| `DNS_ZONE_RESOURCE_GROUP` | Where CI registers your DNS record |

## 3. Develop locally

The template is a normal Docker Compose project:

```bash
docker compose up --build
# frontend on http://localhost:8080
```

Replace `frontend/` and `backend/` with your own services. Rename, add or
remove services freely — but follow the contract below.

## 4. The compose contract

### 4.1 Never hardcode sibling addresses

In Azure your services are **renamed** to `<slug>-<service>`, so
`http://backend:8080` does not resolve there. Read sibling addresses from
environment variables, with the local name only as the default:

```yaml
services:
  frontend:
    environment:
      - BACKEND_URL=${BACKEND_URL:-http://backend:8080}
```

…and declare every such variable in the mapping block so CI can inject the
real address after deployment:

```yaml
x-azure-service-refs:
  frontend:
    BACKEND_URL: backend
```

Unmapped variables keep their defaults and **will not resolve in Azure**.

### 4.2 Exactly one exposed service

Label the single service users should reach with:

```yaml
    labels:
      - "x-azure-expose=true"
```

That service gets `https://<slug>-<service>.<internal-dns-zone>` with a
certificate from the internal CA. Every other service is reachable only from
sibling containers. The deploy fails if zero or multiple services carry the
label (an explicit, documented multi-expose set needs platform-team sign-off).

### 4.3 Limits and restrictions

- **0.5 vCPU / 1 Gi memory per container, 5 replicas max** — enforced by
  Azure Policy; the deployment is denied if you exceed them. Need more?
  Request an exception from the platform team.
- **No `volumes:`** backed by Azure Files — unsupported on this platform.
- Service names: keep them short, lowercase, letters/digits/hyphens. CI
  truncates and hash-suffixes anything that pushes the final app name past
  32 characters.

## 5. Deploy

```bash
git push origin main
```

The workflow (`.github/workflows/deploy.yml`) builds and pushes your images,
deploys via `az containerapp compose`, injects real cross-service addresses,
binds your internal hostname + certificate, and prints your URL in the
**job summary**. Deploys only run from `main` — the platform's OIDC trust is
pinned to that branch, so tokens are simply not issued for other refs.

Your URL resolves **only on the internal network** (during the PoC: from the
platform jumpbox). It will never work from the public internet.

## 6. Secrets in YOUR app

Do not put secrets in your code, your image, your compose file or GitHub.
The base platform does not yet provide a self-service app-secret store — if
your app needs credentials (API keys, connection strings), talk to the
platform team before building. See [SECURITY.md](SECURITY.md).

## 7. Troubleshooting

| Symptom | Likely cause |
|---|---|
| Workflow fails at "Check provisioning" | `provision-fork.yml` hasn't been run for your fork yet — ask an admin |
| `azure/login` fails | You're not on `main`, or the federated credential is missing — contact platform team |
| First deploy shows a failed revision, then recovers | Known preview rough edge — the pull identity attaches right after `compose create`; the follow-up update supersedes the failed revision |
| App deployed but sibling calls fail | Missing/incorrect `x-azure-service-refs` entry |
| URL doesn't resolve | You're not on the internal network, or DNS record creation failed (check the bind step logs) |
| Deployment denied by policy | You exceeded the CPU/memory/replica caps |

Logs: ask the platform team for access to the shared Log Analytics workspace
(`ContainerAppConsoleLogs_CL`, filter on your app names, which all start with
your `REPO_SLUG`).
