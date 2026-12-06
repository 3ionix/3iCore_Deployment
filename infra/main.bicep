// 3iCore backend - per-customer Azure resources.
// Resource-group scoped: infra/deploy.ps1 creates the resource group first.
// Keep this file consistent with docs/deployment-guide.md (sections 2-7).

targetScope = 'resourceGroup'

@description('Short lowercase customer slug used in every resource name (letters, digits, hyphen; 1-9 chars).')
@minLength(1)
@maxLength(9)
param customerCode string

@description('Azure region for all resources. Use one region for the whole deployment.')
param location string = resourceGroup().location

@description('Customer Microsoft Entra tenant (directory) ID. Used for bearer-token validation (AzureAd__TenantId) and, together with aadAppId, for the certificate fallback.')
param tenantId string = ''

@description('SharePoint admin site URL, for example https://contoso-admin.sharepoint.com')
param spoAdminUrl string

@description('Optional term store ID. Leave empty to use the default site collection term store.')
param termStoreId string = ''

@description('Client ID of the frontend API app registration created by infra/setup-entra-app.ps1. Required: it is the JWT audience (AzureAd__ClientId) of the tokens the SPFx frontend sends.')
param aadAppClientId string

@description('Optional client ID of the app registration used by the certificate fallback (AADAppId app setting). Leave empty for the default managed-identity mode.')
param aadAppId string = ''

@description('Azure AI Search pricing tier. Free is not supported because the content index needs the semantic ranker.')
@allowed([
  'basic'
  'standard'
  'standard2'
])
param searchSku string = 'basic'

@description('Optional tags applied to every resource.')
param tags object = {}

var sanitizedCustomerCode = replace(toLower(customerCode), '-', '')
var functionAppName = 'func-3icore-${customerCode}-prod'
var functionPlanName = 'plan-3icore-${customerCode}-prod'
var searchServiceName = 'srch-3icore-${customerCode}-prod'
var keyVaultName = 'kv-3icore-${customerCode}-prod'
var logAnalyticsName = 'log-3icore-${customerCode}-prod'
var appInsightsName = 'appi-3icore-${customerCode}-prod'
var deploymentContainerName = 'deploymentpackage'

// Storage names: 3-24 chars, lowercase letters and digits only. "st3icore" + customer
// stem (15) + "prod" (4) + 5-char resource-group hash = at most 24 chars, and the hash
// keeps the name globally unique per deployment.
var storageAccountName = '${take('st3icore${sanitizedCustomerCode}', 15)}prod${take(uniqueString(resourceGroup().id), 5)}'

// Certificate fallback is opt-in. The runtime authenticates Graph/SharePoint with the
// Function App managed identity unless AADAppId and TenantId are both set AND a
// certificate reference (VaultCertName or Thumbprint) exists - see
// 3iCore_BE/Connections/BackendAuthMode.cs. This template emits AADAppId and TenantId
// only when both values are supplied; add the VaultCertName app setting afterwards to
// switch such a deployment to certificate mode.
var certificateModeAppSettings = (empty(aadAppId) || empty(tenantId)) ? [] : [
  {
    name: 'AADAppId'
    value: aadAppId
  }
  {
    name: 'TenantId'
    value: tenantId
  }
]

// Role definition IDs (built-in Azure roles). Keep these as GUIDs so the assignments
// can use subscriptionResourceId() rather than a fragile role-name lookup.
var roleSearchIndexDataContributor = '8ebe5a00-799e-43f5-93ac-243d3dce84a7'
var roleSearchServiceContributor = '7ca78c08-252a-4471-8644-bb5ff32d4ba0'
var roleStorageBlobDataContributor = 'ba92f5b4-2d11-453d-a403-e96b0029c9fe'
var roleStorageQueueDataContributor = '974c5e8b-45b9-4653-ba55-5f855dd0fb88'
var roleStorageTableDataContributor = '0a9a7e1f-b9d0-4cc4-a60d-0319b160aaa3'
var roleKeyVaultSecretsUser = '4633458b-17de-408a-b874-0445c86b69e6'

resource storage 'Microsoft.Storage/storageAccounts@2023-05-01' = {
  name: storageAccountName
  location: location
  tags: tags
  kind: 'StorageV2'
  sku: {
    name: 'Standard_LRS'
  }
  properties: {
    minimumTlsVersion: 'TLS1_2'
    supportsHttpsTrafficOnly: true
    allowBlobPublicAccess: false
  }
}

resource blobServices 'Microsoft.Storage/storageAccounts/blobServices@2023-05-01' = {
  name: 'default'
  parent: storage
}

// Flex Consumption keeps the deployment package in a blob container. The Function App
// identity (not a key) is authorized to read it through Storage Blob Data Contributor.
resource deploymentContainer 'Microsoft.Storage/storageAccounts/blobServices/containers@2023-05-01' = {
  name: deploymentContainerName
  parent: blobServices
  properties: {
    publicAccess: 'None'
  }
}

resource search 'Microsoft.Search/searchServices@2023-11-01' = {
  name: searchServiceName
  location: location
  tags: tags
  sku: {
    name: searchSku
  }
  properties: {
    replicaCount: 1
    partitionCount: 1
    hostingMode: 'default'
    semanticSearch: 'free'
    // Local (API key) authentication stays ENABLED on purpose: the SPFx frontend
    // queries the indexes directly with a search key exposed by v1/secrets. The
    // aadOrApiKey mode additionally allows the Function App managed identity to use
    // the RBAC roles below. Do NOT set disableLocalAuth: true.
    disableLocalAuth: false
    authOptions: {
      aadOrApiKey: {
        aadAuthFailureMode: 'http401WithBearerChallenge'
      }
    }
  }
}

resource keyVault 'Microsoft.KeyVault/vaults@2023-07-01' = {
  name: keyVaultName
  location: location
  tags: tags
  properties: {
    sku: {
      family: 'A'
      name: 'standard'
    }
    // The vault must live in the tenant that owns the consuming managed identity.
    // In the standard per-customer deployment this equals the customer tenant.
    tenantId: subscription().tenantId
    // Required: @Microsoft.KeyVault(...) references and managed-identity secret reads
    // do not work with access policies (deployment-guide caveat 6).
    enableRbacAuthorization: true
    enableSoftDelete: true
    softDeleteRetentionInDays: 90
    // Purge protection stays disabled so the vault name can be reused after teardown.
    // Enable it if the customer policy requires it (the name then stays reserved).
    enablePurgeProtection: false
  }
}

resource logAnalytics 'Microsoft.OperationalInsights/workspaces@2023-09-01' = {
  name: logAnalyticsName
  location: location
  tags: tags
  properties: {
    sku: {
      name: 'PerGB2018'
    }
    retentionInDays: 30
  }
}

resource appInsights 'Microsoft.Insights/components@2020-02-02' = {
  name: appInsightsName
  location: location
  tags: tags
  kind: 'web'
  properties: {
    Application_Type: 'web'
    WorkspaceResourceId: logAnalytics.id
  }
}

resource functionPlan 'Microsoft.Web/serverfarms@2024-04-01' = {
  name: functionPlanName
  location: location
  tags: tags
  sku: {
    name: 'FC1'
    tier: 'FlexConsumption'
  }
  properties: {
    reserved: true
  }
}

// VERIFY: Flex Consumption is configured with properties.functionAppConfig, which is
// supported by Microsoft.Web/sites@2024-04-01 (the documented Flex Consumption shape).
// Re-check the schema if a newer Bicep CLI starts warning about this resource type.
// App settings are supplied through siteConfig.appSettings, which Flex Consumption
// accepts at this API version (the config/web child resource is the classic-plan path).
resource functionApp 'Microsoft.Web/sites@2024-04-01' = {
  name: functionAppName
  location: location
  kind: 'functionapp,linux'
  tags: tags
  identity: {
    type: 'SystemAssigned'
  }
  properties: {
    serverFarmId: functionPlan.id
    httpsOnly: true
    siteConfig: {
      appSettings: concat([
        {
          name: 'AzureWebJobsStorage__accountName'
          value: storageAccountName
        }
        {
          name: 'StorageAccountName'
          value: storageAccountName
        }
        {
          name: 'SearchUrl'
          value: 'https://${searchServiceName}.search.windows.net'
        }
        {
          name: 'KVVaultUri'
          value: keyVault.properties.vaultUri
        }
        {
          name: 'AdminUrl'
          value: spoAdminUrl
        }
        {
          name: 'TermStoreId'
          value: termStoreId
        }
        {
          name: 'IndexMode'
          value: 'SearchIndex'
        }
        {
          name: 'AzureAd__TenantId'
          value: tenantId
        }
        {
          name: 'AzureAd__ClientId'
          value: aadAppClientId
        }
        {
          name: 'APPLICATIONINSIGHTS_CONNECTION_STRING'
          value: appInsights.properties.ConnectionString
        }
        {
          name: 'FUNCTIONS_EXTENSION_VERSION'
          value: '~4'
        }
        {
          name: 'FUNCTIONS_WORKER_RUNTIME'
          value: 'dotnet-isolated'
        }
      ], certificateModeAppSettings)
      ftpsState: 'Disabled'
      minTlsVersion: '1.2'
    }
    functionAppConfig: {
      deployment: {
        storage: {
          type: 'blobContainer'
          value: 'https://${storageAccountName}.blob.${environment().suffixes.storage}/${deploymentContainerName}'
          authentication: {
            type: 'SystemAssignedIdentity'
          }
        }
      }
      scaleAndConcurrency: {
        instanceMemoryMB: 2048
        maximumInstanceCount: 100
      }
      runtime: {
        name: 'dotnet-isolated'
        version: '10.0'
      }
    }
  }
  dependsOn: [
    deploymentContainer
  ]
}

// Keyless data-plane access for the Function App identity. No keys or connection
// strings are assigned here; AzureWebJobsStorage and SearchKey intentionally stay unset.
resource searchIndexDataContributor 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(functionApp.id, roleSearchIndexDataContributor, search.id)
  scope: search
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roleSearchIndexDataContributor)
    principalId: functionApp.identity.principalId
    principalType: 'ServicePrincipal'
  }
}

resource searchServiceContributor 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(functionApp.id, roleSearchServiceContributor, search.id)
  scope: search
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roleSearchServiceContributor)
    principalId: functionApp.identity.principalId
    principalType: 'ServicePrincipal'
  }
}

resource storageBlobDataContributor 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(functionApp.id, roleStorageBlobDataContributor, storage.id)
  scope: storage
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roleStorageBlobDataContributor)
    principalId: functionApp.identity.principalId
    principalType: 'ServicePrincipal'
  }
}

resource storageQueueDataContributor 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(functionApp.id, roleStorageQueueDataContributor, storage.id)
  scope: storage
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roleStorageQueueDataContributor)
    principalId: functionApp.identity.principalId
    principalType: 'ServicePrincipal'
  }
}

resource storageTableDataContributor 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(functionApp.id, roleStorageTableDataContributor, storage.id)
  scope: storage
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roleStorageTableDataContributor)
    principalId: functionApp.identity.principalId
    principalType: 'ServicePrincipal'
  }
}

resource keyVaultSecretsUser 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(functionApp.id, roleKeyVaultSecretsUser, keyVault.id)
  scope: keyVault
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roleKeyVaultSecretsUser)
    principalId: functionApp.identity.principalId
    principalType: 'ServicePrincipal'
  }
}

@description('Function App name.')
output functionAppName string = functionApp.name

@description('Function App default hostname (without scheme).')
output functionAppHostName string = functionApp.properties.defaultHostName

@description('Azure AI Search service name.')
output searchServiceName string = search.name

@description('Storage account name used by the Functions host and application data.')
output storageAccountName string = storage.name

@description('Key Vault name.')
output keyVaultName string = keyVault.name

@description('Key Vault URI (trailing slash included).')
output keyVaultUri string = keyVault.properties.vaultUri

@description('Application Insights name.')
output appInsightsName string = appInsights.name

@description('Principal (object) ID of the Function App system-assigned identity.')
output principalId string = functionApp.identity.principalId
