// ============================================================================
// One-off platform bootstrap — deploy once per tenant, at subscription scope:
//
//   az deployment sub create \
//     --location <region> \
//     --template-file main.bicep \
//     --parameters main.parameters.example.jsonc
//
// Creates the hub RG (simulated hub network), the platform RG (shared
// Container Apps environment, ACR, Key Vault), Azure Policy quota guardrails
// and the per-repo provisioner function. See platform/README.md for the full
// ordered bootstrap procedure (including the manual GitHub-side steps).
//
// NO secret values appear in this template or its parameter files. The only
// secure input is the optional simulated-jumpbox admin password, prompted at
// deploy time. All operational secrets (webhook secret, GitHub App key, TLS
// cert) live exclusively in Key Vault — see docs/SECURITY.md.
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
// Custom role for the CI cert-binding step: lets a per-repo service principal
// upload/read certificates on the shared CAE without holding Contributor on
// the platform RG. Granted per-repo by the provisioner, scoped to the CAE.
// ----------------------------------------------------------------------------
resource certBinderRole 'Microsoft.Authorization/roleDefinitions@2022-04-01' = {
  name: guid(subscription().id, 'containerapps-cert-binder')
  properties: {
    roleName: 'Container Apps Certificate Binder (custom)'
    description: 'Read the shared Container Apps environment and manage its certificates. Used by per-repo CI identities for custom domain binding only.'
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
// Per-repo provisioner (Azure Function) + its RBAC.
// ----------------------------------------------------------------------------
module provisioner 'modules/provisioner.bicep' = {
  name: 'provisioner'
  scope: platformRg
  params: {
    location: location
    keyVaultName: platform.outputs.keyVaultName
    acrId: platform.outputs.acrId
    acrLoginServer: platform.outputs.acrLoginServer
    caeId: platform.outputs.caeId
    internalDnsZoneName: internalDnsZoneName
    dnsZoneResourceGroup: hubRgName
    certBinderRoleDefinitionId: certBinderRole.id
  }
}

// The provisioner creates per-repo RGs, app registrations' role assignments,
// and managed identities — it needs Contributor + User Access Administrator
// at subscription scope. Constrain further with a custom role in production.
var contributorRoleId = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', 'b24988ac-6180-42a0-ab88-20f7382dd24c')
var userAccessAdminRoleId = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '18d7d88d-d35e-4fb5-a5c3-7773c20a72d9')

resource provisionerContributor 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(subscription().id, 'provisioner-contributor')
  properties: {
    principalId: provisioner.outputs.functionPrincipalId
    roleDefinitionId: contributorRoleId
    principalType: 'ServicePrincipal'
  }
}

resource provisionerUaa 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(subscription().id, 'provisioner-uaa')
  properties: {
    principalId: provisioner.outputs.functionPrincipalId
    roleDefinitionId: userAccessAdminRoleId
    principalType: 'ServicePrincipal'
  }
}

// ----------------------------------------------------------------------------
// Outputs consumed by the manual bootstrap steps (platform/README.md)
// ----------------------------------------------------------------------------
output logAnalyticsWorkspaceId string = hub.outputs.logAnalyticsWorkspaceId
output dnsResolverInboundIp string = hub.outputs.dnsResolverInboundIp
output caeId string = platform.outputs.caeId
output caeStaticIp string = platform.outputs.caeStaticIp
output acrLoginServer string = platform.outputs.acrLoginServer
output keyVaultName string = platform.outputs.keyVaultName
output provisionerFunctionName string = provisioner.outputs.functionAppName
output provisionerPrincipalId string = provisioner.outputs.functionPrincipalId
output certBinderRoleDefinitionId string = certBinderRole.id
