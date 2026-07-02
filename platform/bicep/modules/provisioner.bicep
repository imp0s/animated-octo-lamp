// Per-repo provisioner (spec section 3): an Azure Function that receives the
// GitHub org `repository created` webhook and provisions the per-repo RG,
// Entra app registration (OIDC federated credential), RBAC and repo variables.
//
// All secret configuration (webhook HMAC secret, GitHub App private key) is
// resolved from Key Vault at runtime via Key Vault references — no secret
// values appear here or in app settings source.
param location string
param keyVaultName string
param acrId string
param acrLoginServer string
param caeId string
param internalDnsZoneName string
param dnsZoneResourceGroup string
param certBinderRoleDefinitionId string

@description('Comma-separated allow-list of approved template repos (org/name). Config value, not hardcoded in function logic.')
param allowedTemplateRepos string = ''

@description('GitHub App ID used to write repo variables. The private key lives in Key Vault.')
param gitHubAppId string = ''

@description('GitHub App installation ID for the org.')
param gitHubInstallationId string = ''

@description('Prefix for per-repo resource names (rg-<prefix>-<slug>, app-<prefix>-<slug>). Set to match your internal naming convention.')
param appPrefix string = 'citapp'

var suffix = uniqueString(resourceGroup().id, 'provisioner')
var storageName = 'stprov${suffix}'
var functionName = 'func-poc-provisioner'

resource storage 'Microsoft.Storage/storageAccounts@2023-05-01' = {
  name: storageName
  location: location
  sku: { name: 'Standard_LRS' }
  kind: 'StorageV2'
  properties: {
    minimumTlsVersion: 'TLS1_2'
    allowBlobPublicAccess: false
    allowSharedKeyAccess: true // required by the Functions runtime on Consumption
  }
}

// Table that stores the { repo_full_name -> repo_slug } mapping for
// idempotent redeploys and reverse lookup during support/debugging.
resource tableService 'Microsoft.Storage/storageAccounts/tableServices@2023-05-01' = {
  parent: storage
  name: 'default'
}

resource slugTable 'Microsoft.Storage/storageAccounts/tableServices/tables@2023-05-01' = {
  parent: tableService
  name: 'repoSlugs'
}

resource plan 'Microsoft.Web/serverfarms@2023-12-01' = {
  name: 'plan-${functionName}'
  location: location
  kind: 'functionapp'
  sku: { name: 'Y1', tier: 'Dynamic' }
  properties: { reserved: true }
}

resource func 'Microsoft.Web/sites@2023-12-01' = {
  name: functionName
  location: location
  kind: 'functionapp,linux'
  identity: { type: 'SystemAssigned' }
  properties: {
    serverFarmId: plan.id
    httpsOnly: true
    siteConfig: {
      linuxFxVersion: 'PYTHON|3.11'
      appSettings: [
        { name: 'AzureWebJobsStorage', value: 'DefaultEndpointsProtocol=https;AccountName=${storage.name};EndpointSuffix=${environment().suffixes.storage};AccountKey=${storage.listKeys().keys[0].value}' }
        { name: 'FUNCTIONS_EXTENSION_VERSION', value: '~4' }
        { name: 'FUNCTIONS_WORKER_RUNTIME', value: 'python' }
        // --- secrets: Key Vault references only, never literal values ---
        { name: 'GITHUB_WEBHOOK_SECRET', value: '@Microsoft.KeyVault(VaultName=${keyVaultName};SecretName=github-webhook-secret)' }
        { name: 'GITHUB_APP_PRIVATE_KEY', value: '@Microsoft.KeyVault(VaultName=${keyVaultName};SecretName=github-app-private-key)' }
        // --- non-secret configuration ---
        { name: 'ALLOWED_TEMPLATE_REPOS', value: allowedTemplateRepos }
        { name: 'GITHUB_APP_ID', value: gitHubAppId }
        { name: 'GITHUB_INSTALLATION_ID', value: gitHubInstallationId }
        { name: 'APP_PREFIX', value: appPrefix }
        { name: 'AZURE_SUBSCRIPTION_ID', value: subscription().subscriptionId }
        { name: 'AZURE_TENANT_ID', value: tenant().tenantId }
        { name: 'LOCATION', value: location }
        { name: 'ACR_ID', value: acrId }
        { name: 'ACR_LOGIN_SERVER', value: acrLoginServer }
        { name: 'ACA_ENVIRONMENT_ID', value: caeId }
        { name: 'PLATFORM_KEY_VAULT_NAME', value: keyVaultName }
        { name: 'TLS_CERT_NAME', value: 'internal-wildcard-cert' }
        { name: 'INTERNAL_DNS_ZONE', value: internalDnsZoneName }
        { name: 'DNS_ZONE_RESOURCE_GROUP', value: dnsZoneResourceGroup }
        { name: 'CERT_BINDER_ROLE_DEFINITION_ID', value: certBinderRoleDefinitionId }
        { name: 'STATE_TABLE_ACCOUNT', value: storage.name }
        { name: 'STATE_TABLE_NAME', value: slugTable.name }
      ]
    }
  }
}

// Function identity: read its two secrets from Key Vault ...
resource kv 'Microsoft.KeyVault/vaults@2023-07-01' existing = {
  name: keyVaultName
}

var kvSecretsUserRoleId = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '4633458b-17de-408a-b874-0445c86b69e6')

resource funcKvRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(kv.id, func.id, kvSecretsUserRoleId)
  scope: kv
  properties: {
    principalId: func.identity.principalId
    roleDefinitionId: kvSecretsUserRoleId
    principalType: 'ServicePrincipal'
  }
}

// ... and write the slug-mapping table.
var tableDataContribRoleId = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '0a9a7e1f-b9d0-4cc4-a60d-0319b160aaa3')

resource funcTableRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(storage.id, func.id, tableDataContribRoleId)
  scope: storage
  properties: {
    principalId: func.identity.principalId
    roleDefinitionId: tableDataContribRoleId
    principalType: 'ServicePrincipal'
  }
}

// Subscription-scope roles (Contributor + User Access Administrator) are
// assigned in main.bicep. The Microsoft Graph app permission
// (Application.ReadWrite.OwnedBy) must be granted manually — Bicep cannot
// do it. See platform/README.md step 5.

output functionAppName string = func.name
output functionPrincipalId string = func.identity.principalId
output stateStorageAccount string = storage.name
