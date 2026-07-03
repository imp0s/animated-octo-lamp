// Hub-side wiring created after the platform VNet exists:
// hub -> spoke peering, and the internal DNS zone link for the platform VNet.
param hubVnetName string
param internalDnsZoneName string
param platformVnetId string

resource hubVnet 'Microsoft.Network/virtualNetworks@2024-01-01' existing = {
  name: hubVnetName
}

resource hubToPlatform 'Microsoft.Network/virtualNetworks/virtualNetworkPeerings@2024-01-01' = {
  parent: hubVnet
  name: 'peer-hub-to-platform'
  properties: {
    remoteVirtualNetwork: { id: platformVnetId }
    allowVirtualNetworkAccess: true
    allowForwardedTraffic: true
    allowGatewayTransit: false
  }
}

resource pdns 'Microsoft.Network/privateDnsZones@2024-06-01' existing = {
  name: internalDnsZoneName
}

resource pdnsPlatformLink 'Microsoft.Network/privateDnsZones/virtualNetworkLinks@2024-06-01' = {
  parent: pdns
  name: 'link-platform'
  location: 'global'
  properties: {
    registrationEnabled: false
    virtualNetwork: { id: platformVnetId }
  }
}
