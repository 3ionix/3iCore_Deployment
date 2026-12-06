#Requires -Version 7.0
<#
.SYNOPSIS
    Creates the frontend-facing Entra app registration (API) for the 3iCore backend.

.DESCRIPTION
    Creates (or reuses) a single-tenant app registration that only exposes the API the
    SPFx frontend calls: the identifier URI api://<appId> and the
    user_impersonation/access_as_user scopes. The client ID printed at the end is the
    value to pass to infra/deploy.ps1 as -AadAppClientId (the JWT audience).

    No certificate and no app-only permissions are created here. Graph and SharePoint
    are called with the Function App's managed identity; its application app roles are
    assigned by infra/grant-backend-permissions.ps1 after deploy.ps1.

    The delegated permissions listed in infra/permissions.json (override with
    -PermissionsFile) are added to this registration's requiredResourceAccess as
    ScopeAccess entries. Only delegated permissions are applied here; application
    permissions belong to the managed identity. No admin consent is requested.

    The only remaining manual step for this registration is approving the SPFx API
    access request in the SharePoint admin center, after the SPFx package is deployed.

.EXAMPLE
    pwsh ./infra/setup-entra-app.ps1 -CustomerCode contoso -TenantId 00000000-0000-0000-0000-000000000000
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidatePattern('^[a-z0-9](?:[a-z0-9-]{0,7}[a-z0-9])?$')]
    [string]$CustomerCode,

    [string]$AppDisplayName = '',

    [string]$TenantId = '',

    [string]$PermissionsFile = ''
)

$ErrorActionPreference = 'Stop'

if ([string]::IsNullOrWhiteSpace($AppDisplayName)) {
    $AppDisplayName = "3iCore Backend - $CustomerCode"
}

if ($TenantId) {
    $tenantGuid = [guid]::Empty
    if (-not [guid]::TryParse($TenantId, [ref]$tenantGuid)) {
        throw "TenantId '$TenantId' is not a valid GUID."
    }
    $TenantId = $tenantGuid.Guid
}

function Ensure-GraphModule {
    param([string]$Name)
    if (-not (Get-Module -ListAvailable -Name $Name)) {
        Write-Host "Installing PowerShell module $Name (CurrentUser scope)..." -ForegroundColor Yellow
        if (-not (Get-PackageProvider -Name NuGet -ErrorAction SilentlyContinue)) {
            Install-PackageProvider -Name NuGet -Force -Scope CurrentUser | Out-Null
        }
        Set-PSRepository -Name PSGallery -InstallationPolicy Trusted -ErrorAction SilentlyContinue
        Install-Module -Name $Name -Scope CurrentUser -Repository PSGallery -Force -AllowClobber
    }
    Import-Module -Name $Name -ErrorAction Stop
}

function New-StableGuid {
    param([string]$Name)
    $sha256 = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hash = $sha256.ComputeHash([System.Text.Encoding]::UTF8.GetBytes("3icore-entra:$Name"))
    }
    finally {
        $sha256.Dispose()
    }
    $guidBytes = [byte[]]::new(16)
    [Array]::Copy($hash, $guidBytes, 16)
    return ([guid]::new($guidBytes)).Guid
}

function Get-ApplicationByDisplayName {
    param([string]$DisplayName)
    $escaped = $DisplayName.Replace("'", "''")
    $applications = Get-MgApplication -Filter "displayName eq '$escaped'" -ErrorAction SilentlyContinue
    return $applications | Select-Object -First 1
}

function Resolve-PermissionsFile {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) {
        $Path = Join-Path -Path $PSScriptRoot -ChildPath 'permissions.json'
    }
    elseif (-not [System.IO.Path]::IsPathRooted($Path)) {
        $Path = Join-Path -Path (Get-Location) -ChildPath $Path
    }
    if (-not (Test-Path -Path $Path -PathType Leaf)) {
        throw "Permissions file '$Path' was not found. Create infra/permissions.json or pass -PermissionsFile with an explicit path."
    }
    return (Resolve-Path -Path $Path).Path
}

function Get-PermissionsConfiguration {
    param([string]$Path)
    $resolvedPath = Resolve-PermissionsFile -Path $Path
    try {
        $config = Get-Content -Path $resolvedPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        throw "Permissions file '$resolvedPath' is not valid JSON: $($_.Exception.Message)"
    }
    if (-not $config) {
        throw "Permissions file '$resolvedPath' is empty."
    }
    if (@($config.PSObject.Properties.Name) -notcontains 'resourcePermissions') {
        throw "Permissions file '$resolvedPath' must contain a 'resourcePermissions' array."
    }
    if (@($config.resourcePermissions).Count -eq 0) {
        throw "Permissions file '$resolvedPath' has an empty 'resourcePermissions' array."
    }
    foreach ($resource in @($config.resourcePermissions)) {
        if ([string]::IsNullOrWhiteSpace($resource.resourceAppId)) {
            throw "Permissions file '$resolvedPath' has a resource entry without a 'resourceAppId'."
        }
    }
    return $config
}

$permissionsPath = Resolve-PermissionsFile -Path $PermissionsFile
$permissions = Get-PermissionsConfiguration -Path $permissionsPath

Ensure-GraphModule -Name 'Microsoft.Graph.Authentication'
Ensure-GraphModule -Name 'Microsoft.Graph.Applications'

Write-Host ''
Write-Host '==============================================================' -ForegroundColor Cyan
Write-Host ' 3iCore backend - frontend API app registration' -ForegroundColor Cyan
Write-Host '==============================================================' -ForegroundColor Cyan
Write-Host " Customer code   : $CustomerCode"
Write-Host " App display name: $AppDisplayName"
Write-Host " Permissions file: $permissionsPath"
Write-Host ''

$graphScopes = @('Application.ReadWrite.All')
$context = Get-MgContext
$missingScopes = @()
if ($context) {
    $missingScopes = @($graphScopes | Where-Object { @($context.Scopes) -notcontains $_ })
}
if (-not $context -or ($TenantId -and $context.TenantId -ne $TenantId) -or $missingScopes.Count -gt 0) {
    $connectParameters = @{
        Scopes    = $graphScopes
        NoWelcome = $true
    }
    if ($TenantId) {
        $connectParameters['TenantId'] = $TenantId
    }
    Write-Host 'Connecting to Microsoft Graph (consent prompt may appear)...'
    Connect-MgGraph @connectParameters
    $context = Get-MgContext
}
if (-not $context) {
    throw 'Microsoft Graph connection failed.'
}
Write-Host "Connected to tenant $($context.TenantId)." -ForegroundColor Green

Write-Host '[1/2] Creating or reusing the app registration' -ForegroundColor Cyan
$app = Get-ApplicationByDisplayName -DisplayName $AppDisplayName
if (-not $app) {
    $app = New-MgApplication -DisplayName $AppDisplayName -SignInAudience 'AzureADMyTenant'
    Write-Host "  Created app registration '$AppDisplayName'." -ForegroundColor Green
}
else {
    Write-Host "  Reusing app registration '$AppDisplayName'."
}
$appId = $app.AppId
Write-Host "  Client ID: $appId"

$existingServicePrincipal = Get-MgServicePrincipal -Filter "appId eq '$appId'" -ErrorAction SilentlyContinue |
    Select-Object -First 1
if (-not $existingServicePrincipal) {
    New-MgServicePrincipal -AppId $appId | Out-Null
    Write-Host '  Created the service principal in this tenant.' -ForegroundColor Green
}
else {
    Write-Host '  Reusing the existing service principal.'
}

Write-Host '[2/2] Exposing the API for the SPFx frontend' -ForegroundColor Cyan
$identifierUri = "api://$appId"
$scopeDefinitions = @(
    @{
        Value       = 'user_impersonation'
        DisplayName = 'Access 3iCore Backend as the signed-in user'
        Description = 'Allows the app to access the 3iCore Backend API as the signed-in user.'
    },
    @{
        Value       = 'access_as_user'
        DisplayName = 'Access 3iCore Backend as the signed-in user'
        Description = 'Allows the app to access the 3iCore Backend API as the signed-in user.'
    }
)

$freshApp = Get-MgApplication -ApplicationId $app.Id
$scopeMap = @{}
foreach ($existingScope in @($freshApp.Api.Oauth2PermissionScopes)) {
    if ($null -eq $existingScope) {
        continue
    }
    $scopeMap[$existingScope.Value] = @{
        id                      = $existingScope.Id
        value                   = $existingScope.Value
        adminConsentDisplayName = $existingScope.AdminConsentDisplayName
        adminConsentDescription = $existingScope.AdminConsentDescription
        userConsentDisplayName  = $existingScope.UserConsentDisplayName
        userConsentDescription  = $existingScope.UserConsentDescription
        isEnabled               = $existingScope.IsEnabled
        type                    = $existingScope.Type
    }
}
foreach ($definition in $scopeDefinitions) {
    if (-not $scopeMap.ContainsKey($definition.Value)) {
        # Stable GUID: re-running updates the same scope instead of creating a new one.
        $scopeMap[$definition.Value] = @{
            id                      = New-StableGuid -Name "scope:$($definition.Value)"
            value                   = $definition.Value
            adminConsentDisplayName = $definition.DisplayName
            adminConsentDescription = $definition.Description
            userConsentDisplayName  = 'Access 3iCore Backend as you'
            userConsentDescription  = 'Allows the app to access the 3iCore Backend API as you.'
            isEnabled               = $true
            type                    = 'User'
        }
    }
}

# Delegated permissions come from permissions.json. Application permissions in that
# file are intentionally ignored here: they are assigned to the managed identity by
# grant-backend-permissions.ps1. Scope IDs are looked up dynamically on the resource SP.
$requiredResourceAccessMap = [System.Collections.Specialized.OrderedDictionary]::new()
foreach ($existingRequirement in @($freshApp.RequiredResourceAccess)) {
    if ($null -eq $existingRequirement) {
        continue
    }
    $resourceKey = [string]$existingRequirement.ResourceAppId
    if (-not $requiredResourceAccessMap.Contains($resourceKey)) {
        $requiredResourceAccessMap[$resourceKey] = [System.Collections.Generic.List[object]]::new()
    }
    $accessList = $requiredResourceAccessMap[$resourceKey]
    foreach ($existingAccess in @($existingRequirement.ResourceAccess)) {
        if ($null -eq $existingAccess) {
            continue
        }
        $accessList.Add(@{
            id   = [string]$existingAccess.Id
            type = [string]$existingAccess.Type
        })
    }
}

$delegatedResults = @()
$missingDelegatedScopes = @()
foreach ($resource in @($permissions.resourcePermissions)) {
    $delegatedPermissions = @($resource.delegatedPermissions | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($delegatedPermissions.Count -eq 0) {
        continue
    }
    $resourceName = $resource.resourceName
    if ([string]::IsNullOrWhiteSpace($resourceName)) {
        $resourceName = $resource.resourceAppId
    }
    $resourceSp = Get-MgServicePrincipal -Filter "appId eq '$($resource.resourceAppId)'" -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if (-not $resourceSp) {
        throw "Service principal for $resourceName ($($resource.resourceAppId)) was not found in the current tenant. Ensure that $resourceName is provisioned there."
    }

    $resourceKey = [string]$resource.resourceAppId
    if (-not $requiredResourceAccessMap.Contains($resourceKey)) {
        $requiredResourceAccessMap[$resourceKey] = [System.Collections.Generic.List[object]]::new()
    }
    $accessList = $requiredResourceAccessMap[$resourceKey]
    $existingIds = @($accessList | ForEach-Object { $_.id })

    foreach ($scopeValue in $delegatedPermissions) {
        $scope = @($resourceSp.Oauth2PermissionScopes) | Where-Object { $_.Value -eq $scopeValue } | Select-Object -First 1
        if (-not $scope) {
            $missingDelegatedScopes += [pscustomobject]@{
                ResourceName  = $resourceName
                ResourceAppId = $resource.resourceAppId
                Permission    = $scopeValue
            }
            continue
        }
        $scopeId = [string]$scope.Id
        if ($existingIds -notcontains $scopeId) {
            $accessList.Add(@{
                id   = $scopeId
                type = 'Scope'
            })
            $existingIds += $scopeId
            $delegatedResults += [pscustomobject]@{
                ResourceName = $resourceName
                Permission   = $scopeValue
                Status       = 'added'
            }
        }
        else {
            $delegatedResults += [pscustomobject]@{
                ResourceName = $resourceName
                Permission   = $scopeValue
                Status       = 'already present'
            }
        }
    }
}

if ($missingDelegatedScopes.Count -gt 0) {
    $missingList = ($missingDelegatedScopes | ForEach-Object {
        "  - $($_.ResourceName) ($($_.ResourceAppId)): $($_.Permission)"
    }) -join [Environment]::NewLine
    throw ("The following delegated scopes were not found on their resource service principal(s):" +
        [Environment]::NewLine + $missingList + [Environment]::NewLine +
        "No app registration changes were made. Verify the permission values in '$permissionsPath'.")
}

$requiredResourceAccess = @()
foreach ($resourceKey in $requiredResourceAccessMap.Keys) {
    $requiredResourceAccess += @{
        resourceAppId  = $resourceKey
        resourceAccess = @($requiredResourceAccessMap[$resourceKey].ToArray())
    }
}

# VERIFY: Api is a MicrosoftGraphApiApplication; requestedAccessTokenVersion 2 makes
# v2 tokens (the middleware accepts api://<clientId> and the bare client ID).
Update-MgApplication `
    -ApplicationId $app.Id `
    -SignInAudience 'AzureADMyTenant' `
    -IdentifierUris @($identifierUri) `
    -Api @{
        requestedAccessTokenVersion = 2
        oauth2PermissionScopes      = @($scopeMap.Values)
    } `
    -RequiredResourceAccess @($requiredResourceAccess)
Write-Host "  Application ID URI: $identifierUri" -ForegroundColor Green
Write-Host '  Scopes: user_impersonation, access_as_user' -ForegroundColor Green
Write-Host '  No pre-authorized clients added: SPFx approval stays manual.' -ForegroundColor Yellow
if ($delegatedResults.Count -gt 0) {
    Write-Host '  Delegated permissions on the app registration:' -ForegroundColor Green
    foreach ($result in $delegatedResults) {
        Write-Host ("    {0,-30} {1,-24} {2}" -f $result.ResourceName, $result.Permission, $result.Status)
    }
}
Write-Host '  No admin consent requested by this script.' -ForegroundColor Yellow

Write-Host ''
Write-Host '==============================================================' -ForegroundColor Cyan
Write-Host ' Summary' -ForegroundColor Cyan
Write-Host '==============================================================' -ForegroundColor Cyan
Write-Host "  Customer code        : $CustomerCode"
Write-Host "  App display name     : $AppDisplayName"
Write-Host "  Client ID            : $appId" -ForegroundColor Green
Write-Host "  Tenant ID            : $($context.TenantId)"
Write-Host "  Application ID URI   : $identifierUri"
$delegatedSummary = ($delegatedResults | ForEach-Object { "$($_.ResourceName) $($_.Permission)" }) -join ', '
if ([string]::IsNullOrWhiteSpace($delegatedSummary)) {
    $delegatedSummary = 'none'
}
Write-Host "  Delegated permissions: $delegatedSummary"
Write-Host '  Certificate          : none (backend uses the Function App managed identity)'
Write-Host '  App-only permissions : none (assigned to the managed identity after deploy)'
Write-Host ''
Write-Host "Next steps (use the client ID above as -AadAppClientId):"
Write-Host '  1. Run infra/deploy.ps1 to create the Azure resources:'
Write-Host "       pwsh ./infra/deploy.ps1 -CustomerCode $CustomerCode -TenantId $($context.TenantId) ``"
Write-Host '           -SpoAdminUrl https://<tenant>-admin.sharepoint.com `'
Write-Host "           -AadAppClientId $appId"
Write-Host '  2. Run infra/grant-backend-permissions.ps1 with the principalId printed by deploy.ps1.'
Write-Host '  3. After the SPFx package is deployed, approve its API access request manually:'
Write-Host "       SharePoint admin center -> Advanced -> API access -> approve '$AppDisplayName'."
Write-Host '     The SPFx webApiPermissionRequests resource must be exactly the display name above.'
Write-Host ''
