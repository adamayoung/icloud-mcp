// Staging for the Swift server: a web app on the existing shared App Service plan, at its default
// azurewebsites.net hostname, in a resource group of its own. Production is infra/app.bicep at the
// repo root and shares nothing with this but the plan.
//
// The settings match production's, so the image behaves here as it will after cutover. Left out on
// purpose: custom domain, availability test and alert.
targetScope = 'resourceGroup'

@description('Azure region. Must match the App Service plan\'s region.')
param location string = resourceGroup().location

@description('Public container image to run, e.g. ghcr.io/<owner>/icloud-mcp-swift:<sha>.')
param image string

@description('Globally unique web app name; becomes <name>.azurewebsites.net.')
param appName string = 'icloud-mcp-staging-${uniqueString(resourceGroup().id)}'

@description('Name of the existing Linux App Service plan.')
param planName string

@description('Resource group the plan is in.')
param planResourceGroup string

@description('Comma-separated Apple IDs allowed to use the server, the same list as production.')
@secure() // keeps the Apple ID out of the deployment history and logs
@minLength(1)
param allowedAppleIds string

@description('Staging\'s own Key Vault, holding its own "oauth-token-key". Never production\'s.')
param keyVaultName string

@description('User-assigned identity the app reads that Key Vault with.')
param appIdentityName string

@description('Extra exact https redirect URIs OAuth clients may register, comma-separated.')
param oauthRedirectUris string = ''

@description('Daily Log Analytics ingestion cap in GB. Small, because the free 5 GB a month is shared with production.')
param logDailyCapGb string = '0.025'

resource plan 'Microsoft.Web/serverfarms@2024-04-01' existing = {
  name: planName
  scope: resourceGroup(planResourceGroup)
}

resource appIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' existing = {
  name: appIdentityName
}

resource app 'Microsoft.Web/sites@2024-04-01' = {
  name: appName
  location: location
  kind: 'app,linux,container'
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${appIdentity.id}': {}
    }
  }
  properties: {
    serverFarmId: plan.id
    keyVaultReferenceIdentity: appIdentity.id
    httpsOnly: true
    clientAffinityEnabled: false
    siteConfig: {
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

resource appSettings 'Microsoft.Web/sites/config@2024-04-01' = {
  parent: app
  name: 'appsettings'
  properties: {
    WEBSITES_PORT: '3000'
    WEBSITES_ENABLE_APP_SERVICE_STORAGE: 'false'
    DOCKER_REGISTRY_SERVER_URL: 'https://ghcr.io'
    HOST: '0.0.0.0'
    PORT: '3000'
    LOG_LEVEL: 'info'
    TRUST_PROXY: '1'
    ALLOWED_HOSTS: app.properties.defaultHostName
    ALLOWED_APPLE_IDS: allowedAppleIds
    AUTH_FAILURE_LIMIT: '10'
    AUTH_FAILURE_WINDOW_SECONDS: '900'
    READ_CALLS_PER_MINUTE: '120'
    READ_CALLS_PER_HOUR: '1500'
    WRITE_CALLS_PER_MINUTE: '30'
    WRITE_CALLS_PER_HOUR: '300'
    PUBLIC_URL: 'https://${app.properties.defaultHostName}'
    OAUTH_TOKEN_KEY: '@Microsoft.KeyVault(VaultName=${keyVaultName};SecretName=oauth-token-key)'
    OAUTH_REDIRECT_URIS: oauthRedirectUris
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

resource logs 'Microsoft.OperationalInsights/workspaces@2023-09-01' = {
  name: '${appName}-logs'
  location: location
  properties: {
    sku: {
      name: 'PerGB2018'
    }
    retentionInDays: 30
    workspaceCapping: {
      dailyQuotaGb: json(logDailyCapGb)
    }
  }
}

resource appLogs 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'logs-to-workspace'
  scope: app
  properties: {
    workspaceId: logs.id
    logs: [
      {
        category: 'AppServiceConsoleLogs'
        enabled: true
      }
      {
        category: 'AppServicePlatformLogs'
        enabled: true
      }
    ]
  }
}

output defaultHostName string = app.properties.defaultHostName
