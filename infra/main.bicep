targetScope = 'resourceGroup'

@minLength(1)
@maxLength(64)
@description('Name used as prefix for all resources')
param environmentName string

@description('Primary location for all resources')
param location string = 'centralus'

@description('Deployment tier: Try | Small | Production (must be provided)')
@allowed([
  'Try'
  'Small'
  'Production'
])
param tier string

@description('(Try tier only) existing ACA environment name; blank = create new one')
param acaEnvironmentName string = ''

@description('n8n Docker image')
param image string = 'docker.n8n.io/n8nio/n8n'
@description('Source image on Docker Hub to import into ACR (without tag)')
param sourceImage string = 'docker.io/n8nio/n8n'
@description('Image tag to import into ACR and run')
param imageTag string = 'latest'
@description('Use NFS protocol for Azure Files mounts when persistence is enabled (Small/Prod)')
param useNfs bool = true

// Tier flags
var isTry = tier == 'Try'
var isProd = tier == 'Production'

// Try tier uses app-base directly with no persistence or database
// Determine whether to create a new ACA environment
var createNewEnvironmentTry = isTry && empty(acaEnvironmentName)
var createNewEnvironmentNonTry = !isTry && empty(acaEnvironmentName)

// Common naming for Small/Prod
var baseName = toLower(replace(environmentName, '_', '-'))
var envNameSp = 'env-${baseName}'
var vnetName = 'vnet-${baseName}'
// storage account name: 3-24 lowercase alphanumeric only. Compose from cleaned base + hash, then trim.
var storageHash = toLower(uniqueString(resourceGroup().id, baseName))
var cleanedBase = replace(baseName, '-', '')
var storageAccountRaw = '${cleanedBase}${storageHash}'
var storageAccountName = length(storageAccountRaw) > 24 ? substring(storageAccountRaw, 0, 24) : storageAccountRaw
var fileShareName = 'n8ndata'
var pgServerName = 'pg-${baseName}'
// ACR + user-assigned identity naming
var acrHash = toLower(uniqueString(resourceGroup().id, baseName, 'acr'))
var acrRaw = 'acr${cleanedBase}${acrHash}'
var acrName = length(acrRaw) > 50 ? substring(acrRaw, 0, 50) : acrRaw
var uamiName = 'id-${baseName}'
@secure()
param postgresAdminPassword string = replace(newGuid(), '-', '')

// User-assigned identity shared by the image import script and the Container App pull
resource uami 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: uamiName
  location: location
}

// ACR + one-time image import (all tiers) to avoid Docker Hub pull rate limits
module registry 'modules/acr.bicep' = {
  name: 'acr'
  params: {
    location: location
    acrName: acrName
    sourceImage: sourceImage
    imageTag: imageTag
    userAssignedIdentityId: uami.id
    userAssignedIdentityPrincipalId: uami.properties.principalId
  }
}

// Network + storage for Small/Prod
module persistence 'modules/environment-network.bicep' = if (!isTry) {
  name: 'persistence'
  params: {
    location: location
    vnetName: vnetName
    storageAccountName: storageAccountName
    fileShareName: fileShareName
  // Enable private endpoints for Small and Production tiers
  enablePrivateEndpoints: true
  }
}

// Postgres for Production only
module postgres 'modules/postgres-private.bicep' = if (isProd) {
  name: 'postgres'
  params: {
    location: location
    serverName: pgServerName
    databaseName: 'n8ndb'
    adminLogin: 'n8nadmin'
    delegatedSubnetId: persistence.outputs.dbSubnetId
    adminPassword: postgresAdminPassword
    privateDnsZoneId: persistence.outputs.postgresPrivateDnsZoneId
  }
  dependsOn: [
    persistence
  ]
}

// App for all tiers
module appBase 'modules/app-base.bicep' = {
  name: 'app'
  params: {
    location: location
    envName: isTry 
      ? (empty(acaEnvironmentName) ? 'env-${environmentName}' : acaEnvironmentName)
      : (empty(acaEnvironmentName) ? envNameSp : acaEnvironmentName)
    createNewEnvironment: isTry ? createNewEnvironmentTry : createNewEnvironmentNonTry
    image: registry.outputs.importedImage
    registryServer: registry.outputs.loginServer
    userAssignedIdentityId: uami.id
    cpu: 2
    memory: '4Gi'
  deploymentTier: tier
    // Enable mount only for Small/Prod
  mountEnabled: !isTry
    storageAccountName: !isTry ? persistence.outputs.storageAccountName : ''
    fileShareName: !isTry ? persistence.outputs.fileShareName : ''
    storageAccountKey: !isTry ? persistence.outputs.storageAccountKey : ''
    dbEnabled: isProd
    dbHost: isProd ? postgres.outputs.fqdn : ''
    dbDatabase: isProd ? postgres.outputs.databaseName : ''
    dbUser: isProd ? postgres.outputs.adminLogin : ''
    dbPassword: isProd ? postgres.outputs.adminPassword : ''
    acaSubnetId: !isTry ? persistence.outputs.acaSubnetId : ''
  }
  dependsOn: !isTry ? (isProd ? [ registry, persistence, postgres ] : [ registry, persistence ]) : [ registry ]
}

output AZURE_LOCATION string = location
output AZURE_CONTAINER_APP_NAME string = appBase.outputs.containerAppName
output AZURE_CONTAINER_APP_ENVIRONMENT string = appBase.outputs.environmentName
output CONTAINER_APP_URL string = appBase.outputs.containerAppFqdn
output STORAGE_ACCOUNT string = !isTry ? persistence.outputs.storageAccountName : ''
output FILE_SHARE string = !isTry ? persistence.outputs.fileShareName : ''
output POSTGRES_SERVER string = isProd ? postgres.outputs.serverName : ''
output POSTGRES_FQDN string = isProd ? postgres.outputs.fqdn : ''
output POSTGRES_DB string = isProd ? postgres.outputs.databaseName : ''
output _diagnosticDeploymentTierParam string = tier
