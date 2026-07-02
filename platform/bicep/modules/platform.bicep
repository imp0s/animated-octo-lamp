// Platform resources (rg-poc-platform): spoke VNet peered to hub only,
// shared Container Apps Environment, shared ACR, shared Key Vault, budget.
param location string
param hubVnetId string
param firewallPrivateIp string
param logAnalyticsWorkspaceId string
param monthlyBudgetAmount int
param budgetContactEmails array
@allowed(['Enabled', 'Disabled'])
param acrPublicNetworkAccess string
param budgetStartDate string = utcNow('yyyy-MM-01')

// ACR and Key Vault names are globally unique — derive a stable suffix.
var suffix = uniqueString(resourceGroup().id)
var acrName = 'acrshared${suffix}'
var kvName = 'kv-shared-${substring(suffix, 0, 8)}'

// ---------------------------------------------------------------------------
// Route table: force all egress from the ACA subnet through the hub firewall.
// ---------------------------------------------------------------------------
resource udr 'Microsoft.Network/routeTables@2024-01-01' = {
  name: 'udr-poc-platform'
  location: location
  properties: {
    routes: [
      {
        name: 'default-via-hub-firewall'
        properties: {
          addressPrefix: '0.0.0.0/0'
          nextHopType: 'VirtualAppliance'
          nextHopIpAddress: firewallPrivateIp
        }
      }
    ]
  }
}

// ---------------------------------------------------------------------------
// Spoke VNet — peered to the hub ONLY (no other peerings, ever).
// snet-aca-env is a /24 (min /27, sized for headroom) delegated to ACA.
// ---------------------------------------------------------------------------
resource vnet 'Microsoft.Network/virtualNetworks@2024-01-01' = {
  name: 'vnet-poc-platform'
  location: location
  properties: {
    addressSpace: { addressPrefixes: ['10.1.0.0/23'] }
    subnets: [
      {
        name: 'snet-aca-env'
        properties: {
          addressPrefix: '10.1.0.0/24'
          routeTable: { id: udr.id }
          delegations: [
            {
              name: 'aca'
              properties: { serviceName: 'Microsoft.App/environments' }
            }
          ]
        }
      }
      {
        // Hosts the ACR private endpoint and other platform private endpoints.
        name: 'snet-private-endpoints'
        properties: {
          addressPrefix: '10.1.1.0/26'
          privateEndpointNetworkPolicies: 'Disabled'
        }
      }
    ]
  }
}

resource platformToHub 'Microsoft.Network/virtualNetworks/virtualNetworkPeerings@2024-01-01' = {
  parent: vnet
  name: 'peer-platform-to-hub'
  properties: {
    remoteVirtualNetwork: { id: hubVnetId }
    allowVirtualNetworkAccess: true
    allowForwardedTraffic: true
    allowGatewayTransit: false
    useRemoteGateways: false // flip at go-live when the real hub has a gateway
  }
}

// ---------------------------------------------------------------------------
// Shared Container Apps Environment (spec section 2).
// Workload-profile type (required for future ExpressRoute support),
// internal-only (no public IP), VNet-injected.
// ---------------------------------------------------------------------------
resource cae 'Microsoft.App/managedEnvironments@2024-03-01' = {
  name: 'cae-shared'
  location: location
  properties: {
    vnetConfiguration: {
      infrastructureSubnetId: '${vnet.id}/subnets/snet-aca-env'
      internal: true
    }
    workloadProfiles: [
      { name: 'Consumption', workloadProfileType: 'Consumption' }
    ]
    appLogsConfiguration: {
      destination: 'log-analytics'
      logAnalyticsConfiguration: {
        customerId: reference(logAnalyticsWorkspaceId, '2023-09-01').customerId
        sharedKey: listKeys(logAnalyticsWorkspaceId, '2023-09-01').primarySharedKey
      }
    }
    publicNetworkAccess: 'Disabled'
  }
}

// ---------------------------------------------------------------------------
// Shared ACR — Premium (required for private endpoint), admin user disabled.
// Public network access is parameterised: the spec target is Disabled, but
// GitHub-hosted runners cannot reach a private-endpoint-only registry
// (docs/KNOWN-GAPS.md). The private endpoint is created either way so the
// CAE pulls privately.
// ---------------------------------------------------------------------------
resource acr 'Microsoft.ContainerRegistry/registries@2023-11-01-preview' = {
  name: acrName
  location: location
  sku: { name: 'Premium' }
  properties: {
    adminUserEnabled: false
    publicNetworkAccess: acrPublicNetworkAccess
    networkRuleBypassOptions: 'AzureServices'
  }
}

resource acrPdnsZone 'Microsoft.Network/privateDnsZones@2024-06-01' = {
  name: 'privatelink.azurecr.io'
  location: 'global'
}

resource acrPdnsLink 'Microsoft.Network/privateDnsZones/virtualNetworkLinks@2024-06-01' = {
  parent: acrPdnsZone
  name: 'link-platform'
  location: 'global'
  properties: {
    registrationEnabled: false
    virtualNetwork: { id: vnet.id }
  }
}

resource acrPe 'Microsoft.Network/privateEndpoints@2024-01-01' = {
  name: 'pe-${acrName}'
  location: location
  properties: {
    subnet: { id: '${vnet.id}/subnets/snet-private-endpoints' }
    privateLinkServiceConnections: [
      {
        name: 'acr'
        properties: {
          privateLinkServiceId: acr.id
          groupIds: ['registry']
        }
      }
    ]
  }
}

resource acrPeDns 'Microsoft.Network/privateEndpoints/privateDnsZoneGroups@2024-01-01' = {
  parent: acrPe
  name: 'default'
  properties: {
    privateDnsZoneConfigs: [
      {
        name: 'acr'
        properties: { privateDnsZoneId: acrPdnsZone.id }
      }
    ]
  }
}

// ---------------------------------------------------------------------------
// Shared Key Vault — holds internal-CA-issued TLS certs for custom domain
// bindings, the provisioner's GitHub App private key and the webhook secret.
// RBAC authorisation only (no access policies); purge protection on.
// Public network access stays Enabled for the PoC so GitHub-hosted runners
// can fetch the cert — revisit alongside self-hosted runners (docs/GO-LIVE.md).
// ---------------------------------------------------------------------------
resource kv 'Microsoft.KeyVault/vaults@2023-07-01' = {
  name: kvName
  location: location
  properties: {
    sku: { family: 'A', name: 'standard' }
    tenantId: tenant().tenantId
    enableRbacAuthorization: true
    enableSoftDelete: true
    enablePurgeProtection: true
    publicNetworkAccess: 'Enabled'
  }
}

// ---------------------------------------------------------------------------
// Budget alert on the platform RG (thresholds are placeholders — cost owner
// to supply real figures).
// ---------------------------------------------------------------------------
resource budget 'Microsoft.Consumption/budgets@2023-11-01' = if (!empty(budgetContactEmails)) {
  name: 'budget-rg-poc-platform'
  properties: {
    category: 'Cost'
    amount: monthlyBudgetAmount
    timeGrain: 'Monthly'
    timePeriod: {
      startDate: budgetStartDate
    }
    notifications: {
      at80percent: {
        enabled: true
        operator: 'GreaterThanOrEqualTo'
        threshold: 80
        contactEmails: budgetContactEmails
      }
      at100percent: {
        enabled: true
        operator: 'GreaterThanOrEqualTo'
        threshold: 100
        contactEmails: budgetContactEmails
      }
    }
  }
}

output platformVnetId string = vnet.id
output caeId string = cae.id
output caeStaticIp string = cae.properties.staticIp
output caeDefaultDomain string = cae.properties.defaultDomain
output acrId string = acr.id
output acrLoginServer string = acr.properties.loginServer
output keyVaultName string = kv.name
