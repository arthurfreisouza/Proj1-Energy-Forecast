@maxLength(24)
param name string
param enablePurgeProtection bool
param location string
param tags object

resource keyVault 'Microsoft.KeyVault/vaults@2023-07-01' = {
  name: name
  location: location
  tags: tags
  properties: {
    tenantId: tenant().tenantId
    sku: {
      family: 'A'
      name: 'standard'
    }
    enableRbacAuthorization: true
    enableSoftDelete: true
    softDeleteRetentionInDays: 7
    // The API rejects an explicit false, so omit the property instead.
    enablePurgeProtection: enablePurgeProtection ? true : null
  }
}

output id string = keyVault.id
output name string = keyVault.name
