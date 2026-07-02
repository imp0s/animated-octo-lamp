// Hub resources (rg-poc-hub). PoC stand-ins for a future real hub —
// every [SIMULATED] item below is removed or re-pointed at go-live
// (see docs/GO-LIVE.md).
param location string
param internalDnsZoneName string
param deploySimulatedInternal bool
param jumpboxAdminUsername string
@secure()
param jumpboxAdminPassword string

var hubVnetName = 'vnet-poc-hub'

// ---------------------------------------------------------------------------
// Shared Log Analytics workspace — diagnostics sink for the ACA environment
// and all container apps.
// ---------------------------------------------------------------------------
resource law 'Microsoft.OperationalInsights/workspaces@2023-09-01' = {
  name: 'law-poc-shared'
  location: location
  properties: {
    sku: { name: 'PerGB2018' }
    retentionInDays: 30
  }
}

// ---------------------------------------------------------------------------
// Hub VNet
// ---------------------------------------------------------------------------
var baseSubnets = [
  {
    name: 'AzureFirewallSubnet'
    properties: { addressPrefix: '10.0.0.0/26' }
  }
  {
    name: 'snet-dns-resolver'
    properties: {
      addressPrefix: '10.0.0.64/28'
      delegations: [
        {
          name: 'dnsResolver'
          properties: { serviceName: 'Microsoft.Network/dnsResolvers' }
        }
      ]
    }
  }
]

// [SIMULATED — remove at go-live] internal-user test subnets
var simulatedSubnets = [
  {
    name: 'snet-simulated-internal'
    properties: { addressPrefix: '10.0.1.0/24' }
  }
  {
    name: 'AzureBastionSubnet'
    properties: { addressPrefix: '10.0.2.0/26' }
  }
]

resource hubVnet 'Microsoft.Network/virtualNetworks@2024-01-01' = {
  name: hubVnetName
  location: location
  properties: {
    addressSpace: { addressPrefixes: ['10.0.0.0/16'] }
    subnets: concat(baseSubnets, deploySimulatedInternal ? simulatedSubnets : [])
  }
}

// ---------------------------------------------------------------------------
// Azure Firewall — deny all inbound; allow outbound 443/80 to internet from
// the spoke ranges. (A NAT Gateway is a cheaper alternative if rule-level
// logging is not required — see platform/README.md.)
// ---------------------------------------------------------------------------
resource fwPip 'Microsoft.Network/publicIPAddresses@2024-01-01' = {
  name: 'pip-afw-poc-hub'
  location: location
  sku: { name: 'Standard' }
  properties: { publicIPAllocationMethod: 'Static' }
}

resource fwPolicy 'Microsoft.Network/firewallPolicies@2024-01-01' = {
  name: 'afwp-poc-hub'
  location: location
  properties: { sku: { tier: 'Standard' } }
}

resource fwRules 'Microsoft.Network/firewallPolicies/ruleCollectionGroups@2024-01-01' = {
  parent: fwPolicy
  name: 'DefaultNetworkRuleCollectionGroup'
  properties: {
    priority: 200
    ruleCollections: [
      {
        ruleCollectionType: 'FirewallPolicyFilterRuleCollection'
        name: 'allow-spoke-egress'
        priority: 100
        action: { type: 'Allow' }
        rules: [
          {
            ruleType: 'NetworkRule'
            name: 'spoke-web-egress'
            ipProtocols: ['TCP']
            sourceAddresses: ['10.1.0.0/23']
            destinationAddresses: ['*']
            destinationPorts: ['443', '80']
          }
        ]
      }
    ]
  }
}

resource firewall 'Microsoft.Network/azureFirewalls@2024-01-01' = {
  name: 'afw-poc-hub'
  location: location
  dependsOn: [fwRules]
  properties: {
    sku: { name: 'AZFW_VNet', tier: 'Standard' }
    firewallPolicy: { id: fwPolicy.id }
    ipConfigurations: [
      {
        name: 'ipconfig'
        properties: {
          subnet: { id: '${hubVnet.id}/subnets/AzureFirewallSubnet' }
          publicIPAddress: { id: fwPip.id }
        }
      }
    ]
  }
}

// ---------------------------------------------------------------------------
// Private DNS Resolver. The inbound endpoint IP is what the real on-prem DNS
// servers will conditionally forward to at go-live.
// ---------------------------------------------------------------------------
resource dnsResolver 'Microsoft.Network/dnsResolvers@2022-07-01' = {
  name: 'dnsresolver-poc-hub'
  location: location
  properties: { virtualNetwork: { id: hubVnet.id } }
}

resource dnsResolverInbound 'Microsoft.Network/dnsResolvers/inboundEndpoints@2022-07-01' = {
  parent: dnsResolver
  name: 'inbound'
  location: location
  properties: {
    ipConfigurations: [
      {
        privateIpAllocationMethod: 'Dynamic'
        subnet: { id: '${hubVnet.id}/subnets/snet-dns-resolver' }
      }
    ]
  }
}

// ---------------------------------------------------------------------------
// Private DNS zone for internal app hostnames (spec section 6). One A record
// per exposed service is created by CI; all records point at the CAE's static
// internal IP.
// ---------------------------------------------------------------------------
resource pdns 'Microsoft.Network/privateDnsZones@2024-06-01' = {
  name: internalDnsZoneName
  location: 'global'
}

resource pdnsHubLink 'Microsoft.Network/privateDnsZones/virtualNetworkLinks@2024-06-01' = {
  parent: pdns
  name: 'link-hub'
  location: 'global'
  properties: {
    registrationEnabled: false
    virtualNetwork: { id: hubVnet.id }
  }
}

// ---------------------------------------------------------------------------
// [SIMULATED — remove at go-live] jumpbox VM + Bastion standing in for real
// internal users, who will arrive via ExpressRoute/VPN instead.
// ---------------------------------------------------------------------------
resource bastionPip 'Microsoft.Network/publicIPAddresses@2024-01-01' = if (deploySimulatedInternal) {
  name: 'pip-bastion-poc-hub'
  location: location
  sku: { name: 'Standard' }
  properties: { publicIPAllocationMethod: 'Static' }
}

resource bastion 'Microsoft.Network/bastionHosts@2024-01-01' = if (deploySimulatedInternal) {
  name: 'bastion-poc-hub'
  location: location
  sku: { name: 'Basic' }
  properties: {
    ipConfigurations: [
      {
        name: 'ipconfig'
        properties: {
          subnet: { id: '${hubVnet.id}/subnets/AzureBastionSubnet' }
          publicIPAddress: { id: bastionPip.id }
        }
      }
    ]
  }
}

resource jumpboxNic 'Microsoft.Network/networkInterfaces@2024-01-01' = if (deploySimulatedInternal) {
  name: 'nic-vm-jumpbox-poc'
  location: location
  properties: {
    ipConfigurations: [
      {
        name: 'ipconfig'
        properties: {
          subnet: { id: '${hubVnet.id}/subnets/snet-simulated-internal' }
          privateIPAllocationMethod: 'Dynamic'
        }
      }
    ]
  }
}

resource jumpbox 'Microsoft.Compute/virtualMachines@2024-07-01' = if (deploySimulatedInternal) {
  name: 'vm-jumpbox-poc'
  location: location
  properties: {
    hardwareProfile: { vmSize: 'Standard_B2s' }
    osProfile: {
      computerName: 'jumpbox'
      adminUsername: jumpboxAdminUsername
      adminPassword: jumpboxAdminPassword
    }
    storageProfile: {
      imageReference: {
        publisher: 'MicrosoftWindowsServer'
        offer: 'WindowsServer'
        sku: '2022-datacenter-azure-edition'
        version: 'latest'
      }
      osDisk: {
        createOption: 'FromImage'
        managedDisk: { storageAccountType: 'StandardSSD_LRS' }
      }
    }
    networkProfile: {
      networkInterfaces: [{ id: jumpboxNic.id }]
    }
  }
}

output hubVnetId string = hubVnet.id
output hubVnetName string = hubVnet.name
output firewallPrivateIp string = firewall.properties.ipConfigurations[0].properties.privateIPAddress
output logAnalyticsWorkspaceId string = law.id
output dnsResolverInboundIp string = dnsResolverInbound.properties.ipConfigurations[0].privateIpAddress
output privateDnsZoneId string = pdns.id
