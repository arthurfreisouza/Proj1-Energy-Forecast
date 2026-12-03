using '../main.bicep'

param workload = 'energy'
param environment = 'dev'

// Off in dev so the vault can be purged and its name reused after a teardown.
param enablePurgeProtection = false

// az ad signed-in-user show --query id -o tsv
param developerObjectId = '63a928cd-f93d-4021-9ab2-1d43aca41545'
