# Architecture

Base build. Cross-repo network isolation is **explicitly out of scope** —
see [KNOWN-GAPS.md](KNOWN-GAPS.md) before assuming any control exists.

## Resource topology

```
Hub RG (rg-poc-hub)
 └─ vnet-poc-hub               10.0.0.0/16
     ├─ snet-firewall          10.0.0.0/26      AzureFirewallSubnet
     ├─ snet-dns-resolver      10.0.0.64/28
     ├─ snet-simulated-internal 10.0.1.0/24     [SIMULATED — remove at go-live]
     └─ AzureBastionSubnet     10.0.2.0/26      [SIMULATED — remove at go-live]

Platform RG (rg-poc-platform)
 └─ vnet-poc-platform          10.1.0.0/23      peered to hub ONLY
     ├─ snet-aca-env           10.1.0.0/24      delegated to Microsoft.App/environments
     └─ snet-private-endpoints 10.1.1.0/26      ACR private endpoint

Per-repo RG (rg-<prefix>-<slug>)                one per approved repo
 └─ container apps + AcrPull managed identity   (no VNet, no subnet)
```

### Hub components (PoC stand-ins — see [GO-LIVE.md](GO-LIVE.md))

| Resource | Purpose |
|---|---|
| `afw-poc-hub` | Deny all inbound; allow outbound 443/80 from spoke ranges. (NAT Gateway is a cheaper alternative if rule-level logging isn't needed.) |
| `dnsresolver-poc-hub` | Inbound endpoint = the IP real on-prem DNS servers will conditionally forward to at go-live |
| Private DNS zone (internal app zone) | One A record per exposed service, all → the CAE's static internal IP |
| `vm-jumpbox-poc` + Bastion | **[SIMULATED]** internal test user — replaced by ExpressRoute/VPN users at go-live |
| `law-poc-shared` | Diagnostics sink for the environment and all apps |

### Platform components

| Resource | Key configuration |
|---|---|
| `cae-shared` | Workload-profile environment (Consumption profile), `internal: true`, VNet-injected, public access disabled |
| ACR (shared) | Premium, admin user disabled, private endpoint; public access temporarily Enabled for GitHub-hosted runners (see KNOWN-GAPS) |
| Key Vault (shared) | RBAC-only; holds the one operational secret (the internal TLS cert) |
| `udr-poc-platform` | 0.0.0.0/0 → hub firewall from the ACA subnet |

## Provisioning flow (one-time per fork, entirely GitHub Actions)

There is no Azure Function, no webhook listener, and no infrastructure
outside GitHub in this design — the central repo's own workflows do the
provisioning, authenticated to Azure over OIDC. The only thing that ever ran
outside GitHub is the single one-time creation of that OIDC trust
(`platform/bootstrap-admin-identity.sh` — see platform/README.md §1).

```
developer forks the central repo
        │  GitHub `fork` event (repo is public — anyone can do this)
        ▼
notify-fork.yml   [runs in the central repo, zero privileges]
        └─ files a tracking issue in the central repo

admin reviews the fork, runs provision-fork.yml (workflow_dispatch)
        │  gated by the `fork-provisioning` GitHub Environment
        │  (requires a second admin's approval before proceeding)
        ▼
provision-fork.yml  [runs in the central repo, authenticated via OIDC
                      as the admin identity]
        ├─ 1. verify the target repo's `parent` really is this repo
        ├─ 2. slug = SHA-256(fork's numeric repo id)[:10]
        ├─ 3. create rg-<prefix>-<slug>  (RG only — no VNet/subnet)
        ├─ 4. create app registration + OIDC federated credential,
        │      subject repo:<fork-owner>/<fork-name>:ref:refs/heads/main
        ├─ 5. RBAC: Contributor (own RG), AcrPush, cert secret read,
        │          DNS zone contributor, cert-binder on CAE
        ├─ 6. create + RBAC an AcrPull managed identity
        ├─ 7. commit the slug mapping to platform/state/repo-slugs.json
        └─ 8. print `gh variable set ...` commands in the job summary
              for the fork owner to run themselves — GitHub gives the
              central repo no way to write into an arbitrary fork, so
              this hand-off is the one manual step in the pipeline
```

## Deploy flow (every push to main)

```
push to main
  ├─ azure/login via OIDC (no secrets)
  ├─ rewrite compose: <service> → <slug>-<service>, build: → image:,
  │    validate naming (≤32 chars) + single x-azure-expose service
  ├─ docker build + push  →  acr/<slug>/<service>:<git-sha>
  ├─ az containerapp compose create (first run) / update (after)
  ├─ attach AcrPull identity + pin registry + roll image
  ├─ inject real sibling addresses from x-azure-service-refs
  ├─ bind <slug>-<service>.<zone>: cert from Key Vault + hostname + A record
  └─ job summary: FQDNs + the user-facing URL
```

## Request flow (internal user → app)

```
internal client
  → corp DNS conditional forwarder (*.containers.internal.<org-domain>)
  → dnsresolver-poc-hub inbound endpoint
  → private DNS zone → CAE static internal IP (same IP for every app)
  → Envoy ingress routes by SNI/hostname → the right container app
```

## Naming conventions

| Resource | Pattern | Example |
|---|---|---|
| Repo slug | first 10 hex chars of SHA-256(repo ID)¹ | `a1b2c3d4e5` |
| Container App | `<slug>-<service>` (≤32 chars) | `a1b2c3d4e5-backend` |
| Per-repo RG | `rg-<prefix>-<slug>` | `rg-citapp-a1b2c3d4e5` |
| App registration | `app-<prefix>-<slug>` | `app-citapp-a1b2c3d4e5` |
| Pull identity | `id-<prefix>-<slug>` | `id-citapp-a1b2c3d4e5` |
| ACR image path | `<slug>/<service>:<git-sha>` | `a1b2c3d4e5/backend:9f2e1a0` |
| Internal DNS name | `<slug>-<service>.<internal zone>` | `a1b2c3d4e5-frontend.containers.internal.example.com` |

¹ If the hash starts with a digit it is prefixed with `a` (kept at 10 chars)
— Container App names must start with a letter.

The `<prefix>` is a `provision-fork.yml` workflow input (`app_prefix`,
default `citapp`) — set it to match your internal naming standard.

## Quotas and guardrails

- Azure Policy (subscription scope, covering all per-repo RGs): deny
  containers over **0.5 vCPU / 1 Gi**, deny **maxReplicas > 5** — bypassed
  only by the `quota-exception: approved` tag.
- Budget alerts on the platform RG (cost owner supplies thresholds).
- Environment core quota is a shared pool — monitor
  `az containerapp env list-usages` and alert at 80% (manual setup, see
  platform/README.md).
