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

@description('Public container image to run, e.g. ghcr.io/<owner>/icloud-mcp:<sha>.')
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

@description('Key Vault holding the OAuth token key (secret "oauth-token-key"), created by infra/oauth-setup.sh. Empty leaves OAuth off (Basic auth only).')
param keyVaultName string = ''

@description('User-assigned identity the app reads that Key Vault with, created by infra/oauth-setup.sh.')
param appIdentityName string = ''

@description('Extra exact https redirect URIs OAuth clients may register, comma-separated (Claude and loopback are built in). E.g. another assistant\'s OAuth callback.')
param oauthRedirectUris string = ''

// OAuth lets Claude.ai, Desktop and mobile connect. Its only secret, the token
// encryption key, stays in Key Vault: the app setting is just a reference to it.
var oauthEnabled = !empty(keyVaultName) && !empty(appIdentityName)
var appIdentityId = resourceId('Microsoft.ManagedIdentity/userAssignedIdentities', appIdentityName)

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
  identity: oauthEnabled
    ? {
        type: 'UserAssigned'
        userAssignedIdentities: {
          '${appIdentityId}': {}
        }
      }
    : {
        type: 'None'
      }
  properties: {
    serverFarmId: plan.id
    keyVaultReferenceIdentity: oauthEnabled ? appIdentityId : 'SystemAssigned'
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
  properties: union(baseSettings, oauthEnabled ? oauthSettings : {})
}

var publicHost = empty(customDomain) ? app.properties.defaultHostName : customDomain

var baseSettings = {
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

var oauthSettings = {
  // The issuer and MCP URL Claude sees, so the custom domain when there is one.
  PUBLIC_URL: 'https://${publicHost}'
  OAUTH_TOKEN_KEY: '@Microsoft.KeyVault(VaultName=${keyVaultName};SecretName=oauth-token-key)'
  OAUTH_REDIRECT_URIS: oauthRedirectUris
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
output mcpUrl string = 'https://${publicHost}/mcp'
output oauthEnabled bool = oauthEnabled
