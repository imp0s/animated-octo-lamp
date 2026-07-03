# Go-Live Checklist — Simulated Hub → Real Hub

The PoC targets a brand-new tenant with no existing network. Several hub
components are deliberate stand-ins. Each item below must be re-pointed or
removed before production go-live.

| # | PoC component | At go-live |
|---|---|---|
| 1 | `vnet-poc-platform` peered to `vnet-poc-hub` | Re-peer to the **real** hub VNet (platform VNet peers to the hub **only** — no other peerings, ever). Set `useRemoteGateways: true` if the real hub carries the ExpressRoute/VPN gateway. |
| 2 | `snet-simulated-internal` + `vm-jumpbox-poc` + Bastion | **Remove** (redeploy with `deploySimulatedInternal: false`). Real internal users arrive via ExpressRoute/VPN. |
| 3 | DNS resolution for testers (jumpbox inside linked VNet) | Internal DNS admins add **one** conditional forwarder: the internal app zone → the Private DNS Resolver inbound endpoint IP (a bootstrap output). No further DNS-team changes ever needed. |
| 4 | PoC firewall rules (allow 443/80 outbound from spoke) | Confirm rules match the real egress policy; wire firewall diagnostics into the corporate SIEM. |
| 5 | ACR `publicNetworkAccess: Enabled` (needed by GitHub-hosted runners) | Move CI to self-hosted/private runners, then set `acrPublicNetworkAccess: 'Disabled'` (the private endpoint already exists). |
| 6 | Key Vault public network access Enabled | Same dependency as #5 — restrict once runners are private. |
| 7 | Admin identity: Contributor + User Access Administrator at subscription scope | Replace with a minimal custom role limited to RG create + the specific role IDs `provision_fork.sh` assigns. |
| 8 | `az containerapp compose` (public preview) | Re-validate before production — known issues around variable interpolation and storage mounts. |
| 9 | Policy aliases for Microsoft.App | Re-test the deny rules actually block oversized apps on the current API version. |
| 10 | Internal CA cert in Key Vault | Confirm issuance/renewal process; set Key Vault near-expiry alerts. |

Also file the ADR recording that **cross-repo network isolation is
deliberately out of scope for the base build** (spec §0), so the decision is
traceable when isolation work is layered on later.
