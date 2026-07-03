// ============================================================================
// One-off platform bootstrap. Deployed by the central repo's own
// `infra-bootstrap.yml` GitHub Actions workflow (OIDC, admin-triggered) —
// NOT by anyone running `az` locally. See platform/README.md for the single
// unavoidable manual step that has to precede this (creating the admin
// identity `infra-bootstrap.yml` authenticates as) and platform/bootstrap-
// admin-identity.sh for that script.
//
// Deploying this template is idempotent: re-running it reconciles drift
// rather than failing on resources that already exist, so the admin can run
// `infra-bootstrap.yml` as often as needed to "fix what's broken."
//
// Creates the hub RG (simulated hub network), the platform RG (shared
// Container Apps environment, ACR, Key Vault) and Azure Policy quota
// guardrails. Per-repo (per-fork) provisioning is a separate workflow
// (`provision-fork.yml`) — see docs/ARCHITECTURE.md.
//
// NO secret values appear in this template or its parameter files. The only
// secure input is the optional simulated-jumpbox admin password, prompted at
// deploy time. The only operational secret (the internal-CA TLS cert) lives
// exclusively in Key Vault — see docs/SECURITY.md.
// ============================================================================
targetScope = 'subscription'

@description('Azure region for all resources.')
param location string

@description('Hub resource group name.')
param hubRgName string = 'rg-poc-hub'

@description('Platform resource group name.')
param platformRgName string = 'rg-poc-platform'

@description('Private DNS zone for internal app hostnames. Replace example.com with your internal domain.')
param internalDnsZoneName string = 'containers.internal.example.com'

@description('Deploy the SIMULATED internal-user components (jumpbox VM + Bastion). Remove at go-live.')
param deploySimulatedInternal bool = true

@description('Admin username for the simulated jumpbox VM.')
param jumpboxAdminUsername string = 'pocadmin'

@description('Admin password for the simulated jumpbox VM. Prompted at deploy time; never stored in source control.')
@secure()
param jumpboxAdminPassword string = ''

@description('Monthly budget (in the billing currency) for the platform RG. Cost owner to supply the real figure.')
param monthlyBudgetAmount int = 500

@description('Email addresses for budget alerts.')
param budgetContactEmails array = []

@description('ACR public network access. The spec target is Disabled + private endpoint, but GitHub-hosted runners then cannot push — see docs/KNOWN-GAPS.md. Set Disabled once self-hosted runners are in place.')
@allowed(['Enabled', 'Disabled'])
param acrPublicNetworkAccess string = 'Enabled'

// ----------------------------------------------------------------------------
// Resource groups
// ----------------------------------------------------------------------------
resource hubRg 'Microsoft.Resources/resourceGroups@2024-03-01' = {
  name: hubRgName
  location: location
}

resource platformRg 'Microsoft.Resources/resourceGroups@2024-03-01' = {
  name: platformRgName
  location: location
}

// ----------------------------------------------------------------------------
// Hub (simulated) — VNet, firewall, DNS resolver, private DNS zone,
// Log Analytics, optional jumpbox + Bastion
// ----------------------------------------------------------------------------
module hub 'modules/hub.bicep' = {
  name: 'hub'
  scope: hubRg
  params: {
    location: location
    internalDnsZoneName: internalDnsZoneName
    deploySimulatedInternal: deploySimulatedInternal
    jumpboxAdminUsername: jumpboxAdminUsername
    jumpboxAdminPassword: jumpboxAdminPassword
  }
}

// ----------------------------------------------------------------------------
// Platform — spoke VNet, UDR, shared CAE, ACR, Key Vault, budget
// ----------------------------------------------------------------------------
module platform 'modules/platform.bicep' = {
  name: 'platform'
  scope: platformRg
  params: {
    location: location
    hubVnetId: hub.outputs.hubVnetId
    firewallPrivateIp: hub.outputs.firewallPrivateIp
    logAnalyticsWorkspaceId: hub.outputs.logAnalyticsWorkspaceId
    monthlyBudgetAmount: monthlyBudgetAmount
    budgetContactEmails: budgetContactEmails
    acrPublicNetworkAccess: acrPublicNetworkAccess
  }
}

// Hub-side wiring that depends on the platform VNet existing:
// hub->spoke peering and the private DNS zone link for the platform VNet.
module hubLinks 'modules/hub-links.bicep' = {
  name: 'hub-links'
  scope: hubRg
  params: {
    hubVnetName: hub.outputs.hubVnetName
    internalDnsZoneName: internalDnsZoneName
    platformVnetId: platform.outputs.platformVnetId
  }
}

// ----------------------------------------------------------------------------
// Quota guardrails (Azure Policy). Assigned at SUBSCRIPTION scope, not the
// platform RG: container apps are deployed into the per-repo RGs, which do
// not exist yet at bootstrap time. (Deliberate correction to the spec's
// "platform RG scope" — flagged in docs/KNOWN-GAPS.md.)
// ----------------------------------------------------------------------------
module policy 'modules/policy.bicep' = {
  name: 'quota-policy'
}

// ----------------------------------------------------------------------------
// Custom role for the CI cert-binding step: lets a per-repo (per-fork)
// service principal upload/read certificates on the shared CAE without
// holding Contributor on the platform RG. Assigned per-fork by the
// `provision-fork.yml` workflow, scoped to the CAE only.
// ----------------------------------------------------------------------------
resource certBinderRole 'Microsoft.Authorization/roleDefinitions@2022-04-01' = {
  name: guid(subscription().id, 'containerapps-cert-binder')
  properties: {
    roleName: 'Container Apps Certificate Binder (custom)'
    description: 'Read the shared Container Apps environment and manage its certificates. Used by per-fork CI identities for custom domain binding only.'
    type: 'CustomRole'
    assignableScopes: [subscription().id]
    permissions: [
      {
        actions: [
          'Microsoft.App/managedEnvironments/read'
          'Microsoft.App/managedEnvironments/join/action'
          'Microsoft.App/managedEnvironments/certificates/*'
        ]
        notActions: []
      }
    ]
  }
}

// ----------------------------------------------------------------------------
// Outputs consumed by the bootstrap runbook (platform/README.md) and by the
// provision-fork.yml workflow (certBinderRoleDefinitionId).
// ----------------------------------------------------------------------------
output logAnalyticsWorkspaceId string = hub.outputs.logAnalyticsWorkspaceId
output dnsResolverInboundIp string = hub.outputs.dnsResolverInboundIp
output caeId string = platform.outputs.caeId
output caeStaticIp string = platform.outputs.caeStaticIp
output acrId string = platform.outputs.acrId
output acrLoginServer string = platform.outputs.acrLoginServer
output keyVaultName string = platform.outputs.keyVaultName
output certBinderRoleDefinitionId string = certBinderRole.id
