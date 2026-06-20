@description('Location for resources')
param location string

@description('Globally unique ACR name (5-50 alphanumeric)')
param acrName string

@description('Source image on Docker Hub to import (without tag)')
param sourceImage string = 'docker.io/n8nio/n8n'

@description('Image tag to import and run')
param imageTag string = 'latest'

@description('Target repository path inside the ACR')
param targetRepository string = 'n8nio/n8n'

@description('Resource ID of the user-assigned identity used for import + pull')
param userAssignedIdentityId string

@description('Principal ID of the user-assigned identity')
param userAssignedIdentityPrincipalId string

resource acr 'Microsoft.ContainerRegistry/registries@2023-11-01-preview' = {
  name: acrName
  location: location
  sku: {
    name: 'Basic'
  }
  properties: {
    adminUserEnabled: false
  }
}

// AcrPull: data-plane permission so the Container App identity can pull images
var acrPullRoleId = '7f951dda-4ed3-4680-a7ca-43fe172d538d'
resource acrPull 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(acr.id, userAssignedIdentityPrincipalId, acrPullRoleId)
  scope: acr
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', acrPullRoleId)
    principalId: userAssignedIdentityPrincipalId
    principalType: 'ServicePrincipal'
  }
}

// "Container Registry Data Importer and Data Reader": non-privileged built-in role
// that grants Microsoft.ContainerRegistry/registries/importImage/action, so the
// deployment script can run `az acr import`. Contributor/Owner are privileged roles
// that the tenant blocks from being assigned to managed identities.
var importRoleId = '577a9874-89fd-4f24-9dbd-b5034d0ad23a'
resource acrImporter 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(acr.id, userAssignedIdentityPrincipalId, importRoleId)
  scope: acr
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', importRoleId)
    principalId: userAssignedIdentityPrincipalId
    principalType: 'ServicePrincipal'
  }
}

// One-time server-side import of the n8n image from Docker Hub into ACR.
// After this, the Container App pulls from ACR and never touches Docker Hub
// (so the unauthenticated pull rate limit no longer applies at runtime).
resource importImage 'Microsoft.Resources/deploymentScripts@2023-08-01' = {
  name: 'import-n8n-image'
  location: location
  kind: 'AzureCLI'
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${userAssignedIdentityId}': {}
    }
  }
  properties: {
    azCliVersion: '2.61.0'
    retentionInterval: 'PT1H'
    timeout: 'PT30M'
    cleanupPreference: 'OnSuccess'
    environmentVariables: [
      {
        name: 'ACR_NAME'
        value: acrName
      }
      {
        name: 'SOURCE_IMAGE'
        value: '${sourceImage}:${imageTag}'
      }
      {
        name: 'TARGET_IMAGE'
        value: '${targetRepository}:${imageTag}'
      }
    ]
    scriptContent: '''
      set -e
      for i in $(seq 1 10); do
        if az acr import --name "$ACR_NAME" --source "$SOURCE_IMAGE" --image "$TARGET_IMAGE" --force; then
          echo "Import succeeded"
          exit 0
        fi
        echo "Import attempt $i failed (RBAC propagation or transient). Retrying in 15s..."
        sleep 15
      done
      echo "Import failed after retries"
      exit 1
    '''
  }
  dependsOn: [
    acrImporter
  ]
}

output loginServer string = acr.properties.loginServer
output importedImage string = '${acr.properties.loginServer}/${targetRepository}:${imageTag}'
output acrName string = acr.name
