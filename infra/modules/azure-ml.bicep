@minLength(3)
@maxLength(33)
param name string
param storageAccountId string
param keyVaultId string
param containerRegistryId string
param appInsightsId string
param location string
param tags object

resource workspace 'Microsoft.MachineLearningServices/workspaces@2025-06-01' = {
  name: name
  location: location
  tags: tags
  kind: 'Default'
  sku: {
    name: 'Basic'
    tier: 'Basic'
  }
  identity: {
    type: 'SystemAssigned'
  }
  properties: {
    friendlyName: name
    storageAccount: storageAccountId
    keyVault: keyVaultId
    containerRegistry: containerRegistryId
    applicationInsights: appInsightsId
    publicNetworkAccess: 'Enabled'
    // Required because shared keys are disabled on the storage account.
    systemDatastoresAuthMode: 'identity'
  }
}

output id string = workspace.id
output name string = workspace.name
