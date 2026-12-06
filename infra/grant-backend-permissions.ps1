#Requires -Version 7.0
<#
.SYNOPSIS
    Grants the 3iCore Function App managed identity its app-only SharePoint/Graph roles.

.DESCRIPTION
    Assigns the application app roles the backend needs to the Function App's
    system-assigned managed identity (its service principal in the customer tenant).
    The permission set is read from infra/permissions.json (override with
    -PermissionsFile), which is the single source of truth shared with
    setup-entra-app.ps1. All application permissions in that file are assigned here;
    delegated permissions are ignored (they belong to the app registration).

    Role GUIDs are looked up dynamically from each resource service principal's AppRoles,
    because they differ between APIs/tenants. Every requested role is checked up front:
    missing roles are collected across all resources and reported together instead of
    being silently skipped. The script is idempotent: existing assignments are detected
    with Get-MgServicePrincipalAppRoleAssignment and skipped.

    Run this AFTER infra/deploy.ps1, because the managed identity (and therefore its
    service principal) only exists once the Function App has been deployed.

    Permissions: the signed-in operator needs permission to grant app roles in the
    customer tenant - Cloud Application Administrator, Global Administrator or
    Privileged Role Administrator. The Graph scopes requested below are
    AppRoleAssignment.ReadWrite.All and Directory.Read.All.

    Consent is per resource app: the two SharePoint hosts the backend talks to (the
    site host and the tenant-admin host) share the same SharePoint Online resource app,
    so a single Sites.FullControl.All assignment covers both token audiences.

    There is no Entra portal UI for assigning app roles to a managed identity
    (Enterprise applications -> the managed identity has no "API permissions" page).
    This script is the supported path; the equivalent Graph REST call is
    POST /servicePrincipals/{managedIdentityObjectId}/appRoleAssignments.

.EXAMPLE
    pwsh ./infra/grant-backend-permissions.ps1 `
        -PrincipalId 22222222-2222-2222-2222-222222222222 `
        -CustomerCode contoso

.EXAMPLE
    pwsh ./infra/grant-backend-permissions.ps1 `
        -FunctionAppName func-3icore-contoso-prod `
        -ResourceGroupName rg-3icore-contoso-prod
#>
[CmdletBinding(DefaultParameterSetName = 'PrincipalId')]
param(
    [Parameter(Mandatory = $true, ParameterSetName = 'PrincipalId')]
    [string]$PrincipalId,

    [Parameter(Mandatory = $true, ParameterSetName = 'FunctionApp')]
    [string]$FunctionAppName,

    [Parameter(Mandatory = $true, ParameterSetName = 'FunctionApp')]
    [string]$ResourceGroupName,

    [string]$CustomerCode = '',

    [string]$TenantId = '',

    [string]$PermissionsFile = ''
)

$ErrorActionPreference = 'Stop'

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

function Get-ResourceServicePrincipal {
    param(
        [string]$ResourceAppId,
        [string]$DisplayName
    )
    $resourceSp = Get-MgServicePrincipal -Filter "appId eq '$ResourceAppId'" -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if (-not $resourceSp) {
        throw "Service principal for $DisplayName ($ResourceAppId) was not found in the current tenant. Ensure that $DisplayName is provisioned there."
    }
    return $resourceSp
}

function Get-ApplicationRole {
    param(
        [object]$ServicePrincipal,
        [string]$Value
    )
    return (@($ServicePrincipal.AppRoles) | Where-Object {
        $_.Value -eq $Value -and (@($_.AllowedMemberTypes) -contains 'Application')
    } | Select-Object -First 1)
}

function Grant-AppRoleAssignment {
    param(
        [string]$ClientServicePrincipalId,
        [string]$ResourceServicePrincipalId,
        [string]$AppRoleId,
        [string]$Description
    )
    $existing = Get-MgServicePrincipalAppRoleAssignment -ServicePrincipalId $ClientServicePrincipalId -All -ErrorAction SilentlyContinue |
        Where-Object { $_.AppRoleId -eq $AppRoleId -and $_.ResourceId -eq $ResourceServicePrincipalId } |
        Select-Object -First 1
    if ($existing) {
        Write-Host "  Already present: $Description"
        return 'already present'
    }

    New-MgServicePrincipalAppRoleAssignment `
        -ServicePrincipalId $ClientServicePrincipalId `
        -PrincipalId $ClientServicePrincipalId `
        -ResourceId $ResourceServicePrincipalId `
        -AppRoleId $AppRoleId | Out-Null
    Write-Host "  Granted: $Description" -ForegroundColor Green
    return 'granted'
}

$permissionsPath = Resolve-PermissionsFile -Path $PermissionsFile
$permissions = Get-PermissionsConfiguration -Path $permissionsPath

# Resolve the managed identity object ID from the Function App when not passed directly.
if ($PSCmdlet.ParameterSetName -eq 'FunctionApp') {
    $azCommand = Get-Command az -ErrorAction SilentlyContinue
    if (-not $azCommand) {
        throw "Azure CLI (az) was not found on PATH. Install it from https://learn.microsoft.com/cli/azure/install-azure-cli, or pass -PrincipalId instead."
    }
    $resolvedPrincipalId = (& az functionapp identity show --resource-group $ResourceGroupName --name $FunctionAppName --query principalId -o tsv 2>$null) -join ''
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($resolvedPrincipalId)) {
        throw "The managed identity principal ID of '$FunctionAppName' could not be resolved. Sign in with 'az login' and confirm the Function App name and resource group, or pass -PrincipalId explicitly."
    }
    $PrincipalId = $resolvedPrincipalId.Trim()
}

$principalGuid = [guid]::Empty
if (-not [guid]::TryParse($PrincipalId, [ref]$principalGuid)) {
    throw "PrincipalId '$PrincipalId' is not a valid GUID."
}
$PrincipalId = $principalGuid.Guid

Ensure-GraphModule -Name 'Microsoft.Graph.Authentication'
Ensure-GraphModule -Name 'Microsoft.Graph.Applications'

Write-Host ''
Write-Host '==============================================================' -ForegroundColor Cyan
Write-Host ' 3iCore backend - managed identity app roles' -ForegroundColor Cyan
Write-Host '==============================================================' -ForegroundColor Cyan
if ($CustomerCode) {
    Write-Host " Customer code : $CustomerCode"
}
Write-Host " Managed identity principal ID: $PrincipalId"
Write-Host " Permissions file: $permissionsPath"
Write-Host ''

$graphScopes = @('AppRoleAssignment.ReadWrite.All', 'Directory.Read.All')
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

Write-Host '[1/3] Locating the managed identity service principal' -ForegroundColor Cyan
$managedIdentitySp = Get-MgServicePrincipal -ServicePrincipalId $PrincipalId -ErrorAction SilentlyContinue
if (-not $managedIdentitySp) {
    throw "No service principal with object ID '$PrincipalId' exists in tenant $($context.TenantId). Confirm that deploy.ps1 ran in this tenant and that -PrincipalId is the Function App identity object ID."
}
Write-Host "  Found '$($managedIdentitySp.DisplayName)'." -ForegroundColor Green

# Role GUIDs are looked up dynamically by value; they differ per tenant/API version.
Write-Host '[2/3] Resolving resource service principals and application app roles' -ForegroundColor Cyan
$assignments = @()
$missingRoles = @()
foreach ($resource in @($permissions.resourcePermissions)) {
    $resourceName = $resource.resourceName
    if ([string]::IsNullOrWhiteSpace($resourceName)) {
        $resourceName = $resource.resourceAppId
    }
    $applicationPermissions = @($resource.applicationPermissions | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($applicationPermissions.Count -eq 0) {
        continue
    }

    $resourceSp = Get-ResourceServicePrincipal -ResourceAppId $resource.resourceAppId -DisplayName $resourceName
    Write-Host "  $resourceName ($($resource.resourceAppId)): $($resourceSp.DisplayName)"
    foreach ($roleValue in $applicationPermissions) {
        $role = Get-ApplicationRole -ServicePrincipal $resourceSp -Value $roleValue
        if (-not $role) {
            $missingRoles += [pscustomobject]@{
                ResourceName  = $resourceName
                ResourceAppId = $resource.resourceAppId
                Permission    = $roleValue
            }
            continue
        }
        $assignments += @{
            ResourceName               = $resourceName
            ResourceAppId              = $resource.resourceAppId
            Permission                 = $roleValue
            Description                = "$resourceName $roleValue"
            ResourceServicePrincipalId = $resourceSp.Id
            AppRoleId                  = $role.Id
        }
    }
}

if ($missingRoles.Count -gt 0) {
    $missingList = ($missingRoles | ForEach-Object {
        "  - $($_.ResourceName) ($($_.ResourceAppId)): $($_.Permission)"
    }) -join [Environment]::NewLine
    throw ("The following application app roles were not found on their resource service principal(s):" +
        [Environment]::NewLine + $missingList + [Environment]::NewLine +
        "No assignments were made. Verify the permission values in '$permissionsPath' and that the resource service principals are provisioned in tenant $($context.TenantId).")
}

Write-Host '[3/3] Assigning application app roles to the managed identity' -ForegroundColor Cyan
$results = @()
foreach ($assignment in $assignments) {
    $status = Grant-AppRoleAssignment `
        -ClientServicePrincipalId $managedIdentitySp.Id `
        -ResourceServicePrincipalId $assignment.ResourceServicePrincipalId `
        -AppRoleId $assignment.AppRoleId `
        -Description $assignment.Description
    $results += @{
        ResourceName = $assignment.ResourceName
        Permission   = $assignment.Permission
        Status       = $status
    }
}

Write-Host ''
Write-Host '==============================================================' -ForegroundColor Cyan
Write-Host ' Summary' -ForegroundColor Cyan
Write-Host '==============================================================' -ForegroundColor Cyan
Write-Host "  Managed identity : $($managedIdentitySp.DisplayName)"
Write-Host "  Principal ID     : $($managedIdentitySp.Id)"
Write-Host ''
Write-Host ("  {0,-30} {1,-28} {2}" -f 'Resource', 'Permission', 'Result')
Write-Host ("  {0,-30} {1,-28} {2}" -f ('-' * 30), ('-' * 28), ('-' * 8))
foreach ($result in $results) {
    Write-Host ("  {0,-30} {1,-28} {2}" -f $result.ResourceName, $result.Permission, $result.Status)
}
Write-Host ''
Write-Host 'One SharePoint Online assignment covers both SharePoint hosts (site and tenant-admin).'
Write-Host 'Changes can take a few minutes to propagate; a 401/403 from SharePoint or Graph right after'
Write-Host 'this script usually means the token cache is stale, not that the assignment is missing.'
Write-Host ''
Write-Host 'Re-running this script is safe: existing assignments are detected and skipped.' -ForegroundColor Green
Write-Host ''
