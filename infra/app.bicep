// Linux web app running the iCloud MCP container, on an EXISTING App Service plan (planName)
// that other apps may share and that may live in another resource group.
// The app holds no Apple credentials: callers send them on every request.
//
// The custom domain's hostname binding and managed certificate are created once
// by infra/custom-domain.sh, not here: declaring them in Bicep makes every
// deploy briefly drop the certificate (the binding has to be re-created without
// SSL before the certificate can be re-attached). Incremental deployments
// leave bindings they don't declare alone.
targetScope = 'resourceGroup'

@description('Azure region. Must match the App Service plan\'s region.')
param location string = resourceGroup().location

@description('Public container image to run, e.g. ghcr.io/<owner>/icloud-mcp:<sha>.')
param image string

@description('Globally unique web app name; becomes <name>.azurewebsites.net.')
param appName string = 'icloud-mcp-${uniqueString(resourceGroup().id)}'

@description('Name of the existing Linux App Service plan. Basic (B1) or higher is needed for Always On and managed certificates.')
param planName string

@description('Resource group the plan is in.')
param planResourceGroup string = resourceGroup().name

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

@description('Email address for uptime alerts. Empty skips the alert (the availability test still runs). Passed from a repo secret so it stays out of the public repo.')
@secure() // keeps the address out of the deployment history
param alertEmail string = ''

@description('Seconds between availability checks from each location (300, 600 or 900). Each check is billed, so the default is every 15 minutes.')
@allowed([
  300
  600
  900
])
param availabilityTestFrequency int = 900

@description('Days to keep App Service logs (including the audit log) in Log Analytics. 31 or fewer is included at no extra retention cost.')
@minValue(30)
@maxValue(730)
param logRetentionDays int = 30

@description('Daily Log Analytics ingestion cap in GB, so a log storm cannot run up a bill. The first 5 GB a month are free.')
param logDailyCapGb string = '0.15'

// OAuth lets Claude.ai, Desktop and mobile connect. Its only secret, the token
// encryption key, stays in Key Vault: the app setting is just a reference to it.
var oauthEnabled = !empty(keyVaultName) && !empty(appIdentityName)
var appIdentityId = resourceId('Microsoft.ManagedIdentity/userAssignedIdentities', appIdentityName)

resource plan 'Microsoft.Web/serverfarms@2024-04-01' existing = {
  name: planName
  scope: resourceGroup(planResourceGroup)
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
  // Per-Apple-ID tool call limits (a runaway-agent safety net). These are the code's defaults,
  // listed here so they're easy to find and change.
  READ_CALLS_PER_MINUTE: '120'
  READ_CALLS_PER_HOUR: '1500'
  WRITE_CALLS_PER_MINUTE: '30'
  WRITE_CALLS_PER_HOUR: '300'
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

// Monitoring. App Service console output (the JSON request and audit log lines) goes to a Log
// Analytics workspace. Application Insights runs an availability test against /healthz on the
// public host and, when alertEmail is set, emails it when the server stops answering.
resource logs 'Microsoft.OperationalInsights/workspaces@2023-09-01' = {
  name: '${appName}-logs'
  location: location
  properties: {
    sku: {
      name: 'PerGB2018'
    }
    retentionInDays: logRetentionDays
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
        category: 'AppServiceConsoleLogs' // stdout: request log and audit lines
        enabled: true
      }
      {
        category: 'AppServicePlatformLogs' // container starts, image pulls, health check restarts
        enabled: true
      }
    ]
  }
}

resource insights 'Microsoft.Insights/components@2020-02-02' = {
  name: '${appName}-insights'
  location: location
  kind: 'web'
  properties: {
    Application_Type: 'web'
    WorkspaceResourceId: logs.id
    // Only the availability test writes here; the app itself sends no telemetry.
    DisableIpMasking: false
    IngestionMode: 'LogAnalytics'
  }
}

var healthUrl = 'https://${publicHost}/healthz'
// Three regions, so one region's network blip doesn't page anyone; the alert needs two to fail.
var testLocations = [
  'emea-gb-db3-azr' // UK South
  'emea-nl-ams-azr' // West Europe
  'us-va-ash-azr' // East US
]

resource uptime 'Microsoft.Insights/webtests@2022-06-15' = {
  name: '${appName}-uptime'
  location: location
  kind: 'standard'
  tags: {
    'hidden-link:${insights.id}': 'Resource'
  }
  properties: {
    SyntheticMonitorId: '${appName}-uptime'
    Name: 'MCP server health'
    Kind: 'standard'
    Enabled: true
    Frequency: availabilityTestFrequency
    Timeout: 30
    RetryEnabled: true
    Locations: [for id in testLocations: { Id: id }]
    Request: {
      RequestUrl: healthUrl
      HttpVerb: 'GET'
      ParseDependentRequests: false
    }
    ValidationRules: {
      ExpectedHttpStatusCode: 200
      SSLCheck: true
      SSLCertRemainingLifetimeCheck: 7
      ContentValidation: {
        ContentMatch: '"status":"ok"'
        IgnoreCase: false
        PassIfTextFound: true
      }
    }
  }
}

resource alertGroup 'Microsoft.Insights/actionGroups@2023-01-01' = if (!empty(alertEmail)) {
  name: '${appName}-alerts'
  location: 'global'
  properties: {
    groupShortName: 'icloudmcp'
    enabled: true
    emailReceivers: [
      {
        name: 'owner'
        emailAddress: alertEmail
        useCommonAlertSchema: true
      }
    ]
  }
}

resource downAlert 'Microsoft.Insights/metricAlerts@2018-03-01' = if (!empty(alertEmail)) {
  name: '${appName}-down'
  location: 'global'
  properties: {
    description: 'The MCP server health check failed from 2 or more regions.'
    severity: 1
    enabled: true
    scopes: [
      uptime.id
      insights.id
    ]
    evaluationFrequency: 'PT5M'
    windowSize: 'PT15M'
    criteria: {
      'odata.type': 'Microsoft.Azure.Monitor.WebtestLocationAvailabilityCriteria'
      webTestId: uptime.id
      componentId: insights.id
      failedLocationCount: 2
    }
    autoMitigate: true
    actions: [
      {
        actionGroupId: alertGroup.id
      }
    ]
  }
}

output appName string = app.name
output defaultHostName string = app.properties.defaultHostName
// Value for the asuid.<subdomain> TXT record that proves you own the custom domain.
output customDomainVerificationId string = app.properties.customDomainVerificationId
output mcpUrl string = 'https://${publicHost}/mcp'
output oauthEnabled bool = oauthEnabled
output logWorkspaceName string = logs.name
