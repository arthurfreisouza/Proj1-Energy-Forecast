// Least-privilege access for the workload identity and, optionally, one developer.
param workspaceName string
param workspaceStorageName string
param dataLakeName string
param keyVaultName string
param containerRegistryName string
param identityPrincipalId string
param developerObjectId string

var roles = {
  storageBlobDataContributor: 'ba92f5b4-2d11-453d-a403-e96b0029c9fe'
  storageFileDataPrivilegedContributor: '69566ab7-960f-475b-8e7c-b3118f30c6bd'
  keyVaultSecretsUser: '4633458b-17de-408a-b874-0445c86b69e6'
  acrPull: '7f951dda-4ed3-4680-a7ca-43fe172d538d'
  azureMlDataScientist: 'f6c7c914-8db3-469d-8ca1-694a8f32e121'
}

var identityPrincipal = [{ id: identityPrincipalId, type: 'ServicePrincipal' }]
var developerPrincipal = empty(developerObjectId) ? [] : [{ id: developerObjectId, type: 'User' }]
var principals = concat(identityPrincipal, developerPrincipal)
var principalCount = empty(developerObjectId) ? 1 : 2

resource workspace 'Microsoft.MachineLearningServices/workspaces@2025-06-01' existing = {
  name: workspaceName
}

resource workspaceStorage 'Microsoft.Storage/storageAccounts@2023-05-01' existing = {
  name: workspaceStorageName
}

resource dataLake 'Microsoft.Storage/storageAccounts@2023-05-01' existing = {
  name: dataLakeName
}

resource keyVault 'Microsoft.KeyVault/vaults@2023-07-01' existing = {
  name: keyVaultName
}

resource registry 'Microsoft.ContainerRegistry/registries@2023-07-01' existing = {
  name: containerRegistryName
}

// Workload identity + developer

resource workspaceDataScientist 'Microsoft.Authorization/roleAssignments@2022-04-01' = [
  for i in range(0, principalCount): {
    scope: workspace
    name: guid(workspace.id, principals[i].id, roles.azureMlDataScientist)
    properties: {
      roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.azureMlDataScientist)
      principalId: principals[i].id
      principalType: principals[i].type
    }
  }
]

resource workspaceStorageBlob 'Microsoft.Authorization/roleAssignments@2022-04-01' = [
  for i in range(0, principalCount): {
    scope: workspaceStorage
    name: guid(workspaceStorage.id, principals[i].id, roles.storageBlobDataContributor)
    properties: {
      roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.storageBlobDataContributor)
      principalId: principals[i].id
      principalType: principals[i].type
    }
  }
]

resource dataLakeBlob 'Microsoft.Authorization/roleAssignments@2022-04-01' = [
  for i in range(0, principalCount): {
    scope: dataLake
    name: guid(dataLake.id, principals[i].id, roles.storageBlobDataContributor)
    properties: {
      roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.storageBlobDataContributor)
      principalId: principals[i].id
      principalType: principals[i].type
    }
  }
]

// Workload identity only

resource keyVaultSecrets 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: keyVault
  name: guid(keyVault.id, identityPrincipalId, roles.keyVaultSecretsUser)
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.keyVaultSecretsUser)
    principalId: identityPrincipalId
    principalType: 'ServicePrincipal'
  }
}

resource registryPull 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: registry
  name: guid(registry.id, identityPrincipalId, roles.acrPull)
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.acrPull)
    principalId: identityPrincipalId
    principalType: 'ServicePrincipal'
  }
}

// Developer only: notebooks and other files in the workspace file share

resource workspaceStorageFiles 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (!empty(developerObjectId)) {
  scope: workspaceStorage
  name: guid(workspaceStorage.id, developerObjectId, roles.storageFileDataPrivilegedContributor)
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.storageFileDataPrivilegedContributor)
    principalId: developerObjectId
    principalType: 'User'
  }
}
