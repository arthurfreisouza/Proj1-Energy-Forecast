using '../main.bicep'

param workload = 'energy'
param environment = 'dev'

// Off in dev so the vault can be purged and its name reused after a teardown.
param enablePurgeProtection = false

// az ad signed-in-user show --query id -o tsv
param developerObjectId = '66ad91f7-5bc5-4d17-a1ed-dc9606f5ccc5'
