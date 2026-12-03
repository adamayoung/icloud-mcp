// App Service plan + Linux web app running the iCloud MCP container.
// The app holds no Apple credentials: callers send them on every request.
//
// The custom domain's hostname binding and managed certificate are created once
// by infra/custom-domain.sh, not here: declaring them in Bicep makes every
// deploy briefly drop the certificate (the binding has to be re-created without
// SSL before the certificate can be re-attached). Incremental deployments
// leave bindings they don't declare alone.
targetScope = 'resourceGroup'

@description('Azure region. Defaults to the resource group location.')
param location string = resourceGroup().location

@description('Public container image to run, e.g. ghcr.io/adamayoung/icloud-mcp:<sha>.')
param image string

@description('Globally unique web app name; becomes <name>.azurewebsites.net.')
param appName string = 'icloud-mcp-${uniqueString(resourceGroup().id)}'

@description('App Service plan SKU. Basic (B1) or higher is needed for Always On and managed certificates.')
@allowed([
  'B1'
  'B2'
  'B3'
  'S1'
  'P0v3'
  'P1v3'
])
param planSku string = 'B1'

@description('Comma-separated Apple IDs allowed to use the server. Empty allows any (not recommended).')
@secure() // keeps the Apple ID out of the deployment history and logs
param allowedAppleIds string = ''

@description('Custom domain clients use, e.g. icloud-mcp.example.com. Empty for none.')
param customDomain string = ''

resource plan 'Microsoft.Web/serverfarms@2024-04-01' = {
  name: '${appName}-plan'
  location: location
  kind: 'linux'
  sku: {
    name: planSku
  }
  properties: {
    reserved: true // Linux
  }
}

resource app 'Microsoft.Web/sites@2024-04-01' = {
  name: appName
  location: location
  kind: 'app,linux,container'
  properties: {
    serverFarmId: plan.id
    httpsOnly: true
    clientAffinityEnabled: false
    siteConfig: {
      // A public image, so App Service pulls it without registry credentials.
      linuxFxVersion: 'DOCKER|${image}'
      alwaysOn: true
      healthCheckPath: '/healthz'
      http20Enabled: true
      minTlsVersion: '1.2'
      scmMinTlsVersion: '1.2'
      ftpsState: 'Disabled'
    }
  }
}

// Settings live in their own resource so they can use the app's real default
// hostname (newer apps can get a region-specific one).
resource appSettings 'Microsoft.Web/sites/config@2024-04-01' = {
  parent: app
  name: 'appsettings'
  properties: {
    WEBSITES_PORT: '3000'
    WEBSITES_ENABLE_APP_SERVICE_STORAGE: 'false'
    DOCKER_REGISTRY_SERVER_URL: 'https://ghcr.io'
    NODE_ENV: 'production'
    HOST: '0.0.0.0'
    PORT: '3000'
    LOG_LEVEL: 'info'
    // One trusted hop: App Service's front end, which appends the client IP to X-Forwarded-For.
    TRUST_PROXY: '1'
    ALLOWED_HOSTS: empty(customDomain)
      ? app.properties.defaultHostName
      : '${app.properties.defaultHostName},${customDomain}'
    ALLOWED_APPLE_IDS: allowedAppleIds
    AUTH_FAILURE_LIMIT: '10'
    AUTH_FAILURE_WINDOW_SECONDS: '900'
  }
}

// Turn off basic-auth publishing (FTP and Kudu/SCM passwords).
resource ftpPolicy 'Microsoft.Web/sites/basicPublishingCredentialsPolicies@2024-04-01' = {
  parent: app
  name: 'ftp'
  properties: {
    allow: false
  }
}

resource scmPolicy 'Microsoft.Web/sites/basicPublishingCredentialsPolicies@2024-04-01' = {
  parent: app
  name: 'scm'
  properties: {
    allow: false
  }
}

output appName string = app.name
output defaultHostName string = app.properties.defaultHostName
// Value for the asuid.<subdomain> TXT record that proves you own the custom domain.
output customDomainVerificationId string = app.properties.customDomainVerificationId
output mcpUrl string = 'https://${empty(customDomain) ? app.properties.defaultHostName : customDomain}/mcp'
