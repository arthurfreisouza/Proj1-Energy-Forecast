// Azure Machine Learning platform: composes the modules in ./modules.
// The resource group must already exist.
targetScope = 'resourceGroup'

@description('Short workload name, used in every resource name.')
@minLength(2)
@maxLength(8)
param workload string

@description('Target environment.')
@allowed(['dev', 'prod'])
param environment string

@description('Azure region.')
param location string = resourceGroup().location

@description('Log Analytics daily ingestion cap, in GB.')
param logDailyCapGb int = 1

@description('Key Vault purge protection. Cannot be turned off once enabled.')
param enablePurgeProtection bool = true

@description('VM size of the training cluster.')
param computeVmSize string = 'Standard_DS3_v2'

@description('Maximum nodes of the training cluster. The minimum is always 0.')
@minValue(1)
param computeMaxNodes int = 2

@description('Optional Entra object ID of a user to grant data access. Empty skips it.')
param developerObjectId string = ''

var suffix = take(uniqueString(resourceGroup().id), 6)
var tags = {
  workload: workload
  environment: environment
  managedBy: 'bicep'
}

module identity 'modules/managed-identity.bicep' = {
  name: 'managed-identity'
  params: {
    name: 'id-${workload}'
    location: location
    tags: tags
  }
}

module monitoring 'modules/monitoring.bicep' = {
  name: 'monitoring'
  params: {
    logAnalyticsName: 'log-${workload}-${environment}'
    appInsightsName: 'appi-${workload}-${environment}'
    dailyCapGb: logDailyCapGb
    location: location
    tags: tags
  }
}

module keyVault 'modules/key-vault.bicep' = {
  name: 'key-vault'
  params: {
    name: 'kv-${workload}-${environment}-${suffix}'
    enablePurgeProtection: enablePurgeProtection
    location: location
    tags: tags
  }
}

module containerRegistry 'modules/container-registry.bicep' = {
  name: 'container-registry'
  params: {
    name: 'cr${workload}${environment}${suffix}'
    location: location
    tags: tags
  }
}

// Workspace default storage: Azure ML does not support HNS on this account.
module workspaceStorage 'modules/storage-account.bicep' = {
  name: 'workspace-storage'
  params: {
    name: 'stml${workload}${environment}${suffix}'
    location: location
    tags: tags
  }
}

// Project data lake (ADLS Gen2).
module dataLake 'modules/storage-account.bicep' = {
  name: 'data-lake'
  params: {
    name: 'stdl${workload}${environment}${suffix}'
    enableHierarchicalNamespace: true
    containerNames: ['source', 'raw', 'processed', 'inference-logs']
    location: location
    tags: tags
  }
}

module azureMl 'modules/azure-ml.bicep' = {
  name: 'azure-ml'
  params: {
    name: 'mlw-${workload}-${environment}'
    storageAccountId: workspaceStorage.outputs.id
    keyVaultId: keyVault.outputs.id
    containerRegistryId: containerRegistry.outputs.id
    appInsightsId: monitoring.outputs.appInsightsId
    location: location
    tags: tags
  }
}

module roleAssignments 'modules/role-assignments.bicep' = {
  name: 'role-assignments'
  params: {
    workspaceName: azureMl.outputs.name
    workspaceStorageName: workspaceStorage.outputs.name
    dataLakeName: dataLake.outputs.name
    keyVaultName: keyVault.outputs.name
    containerRegistryName: containerRegistry.outputs.name
    identityPrincipalId: identity.outputs.principalId
    developerObjectId: developerObjectId
  }
}

module compute 'modules/azure-ml-compute.bicep' = {
  name: 'azure-ml-compute'
  params: {
    workspaceName: azureMl.outputs.name
    identityId: identity.outputs.id
    vmSize: computeVmSize
    maxNodes: computeMaxNodes
    location: location
    tags: tags
  }
  dependsOn: [roleAssignments]
}

output workspaceName string = azureMl.outputs.name
output dataLakeName string = dataLake.outputs.name
output keyVaultName string = keyVault.outputs.name
output containerRegistryName string = containerRegistry.outputs.name
output identityClientId string = identity.outputs.clientId
output computeName string = compute.outputs.name
