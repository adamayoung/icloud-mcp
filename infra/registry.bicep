// Container registry the web app pulls its image from. Deployed before the
// image is pushed, so the web app never references a registry that isn't there.
targetScope = 'resourceGroup'

@description('Azure region. Defaults to the resource group location.')
param location string = resourceGroup().location

@description('Globally unique registry name (5-50 lowercase letters and digits).')
@minLength(5)
@maxLength(50)
param registryName string = 'icloudmcp${uniqueString(resourceGroup().id)}'

resource registry 'Microsoft.ContainerRegistry/registries@2023-07-01' = {
  name: registryName
  location: location
  sku: {
    name: 'Basic'
  }
  properties: {
    // No admin user or passwords: the web app pulls with its managed identity
    // and the GitHub workflow pushes with its federated (OIDC) identity.
    adminUserEnabled: false
    anonymousPullEnabled: false
  }
}

output registryName string = registry.name
output loginServer string = registry.properties.loginServer
