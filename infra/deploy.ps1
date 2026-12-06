#Requires -Version 7.0
<#
.SYNOPSIS
    Deploys the per-customer 3iCore Azure resources from infra/main.bicep.

.DESCRIPTION
    Creates (or reuses) the resource group, compiles and deploys main.bicep, prints the
    deployment outputs and the remaining manual steps. Re-running is safe: the Bicep
    deployment is declarative and role-assignment names are deterministic.

    The backend calls Graph/SharePoint with the Function App's system-assigned managed
    identity. The principal ID printed at the end is what infra/grant-backend-permissions.ps1
    needs for the app-only app roles.

    The Entra app registration created by infra/setup-entra-app.ps1 is only the API the
    SPFx frontend calls. Its client ID is required here as -AadAppClientId because it is
    the JWT audience. -AadAppId exists only for the certificate fallback (see
    BackendAuthMode.cs); leave it empty for managed identity.

.EXAMPLE
    pwsh ./infra/deploy.ps1 -CustomerCode contoso -TenantId 00000000-0000-0000-0000-000000000000 `
        -SpoAdminUrl https://contoso-admin.sharepoint.com -AadAppClientId 11111111-1111-1111-1111-111111111111
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidatePattern('^[a-z0-9](?:[a-z0-9-]{0,7}[a-z0-9])?$')]
    [string]$CustomerCode,

    [string]$Location = 'swedencentral',

    [Parameter(Mandatory = $true)]
    [string]$TenantId,

    [Parameter(Mandatory = $true)]
    [string]$SpoAdminUrl,

    [string]$TermStoreId = '',

    [Parameter(Mandatory = $true)]
    [string]$AadAppClientId,

    # Certificate fallback only (app registration that owns the certificate). Leave
    # empty for the default managed-identity mode; see BackendAuthMode.cs.
    [string]$AadAppId = '',

    [ValidateSet('basic', 'standard', 'standard2')]
    [string]$SearchSku = 'basic',

    [string]$ResourceGroupName = '',

    [hashtable]$Tags = @{}
)

$ErrorActionPreference = 'Stop'

function Assert-AzSuccess {
    param([string]$Operation)
    if ($LASTEXITCODE -ne 0) {
        throw "$Operation failed (az exit code $LASTEXITCODE)."
    }
}

function Get-OutputValue {
    param(
        [object]$Outputs,
        [string]$Name
    )
    $property = $Outputs.PSObject.Properties[$Name]
    if (-not $property) {
        throw "Deployment output '$Name' was not found."
    }
    return $property.Value.value
}

$tenantGuid = [guid]::Empty
if (-not [guid]::TryParse($TenantId, [ref]$tenantGuid)) {
    throw "TenantId '$TenantId' is not a valid GUID."
}
$TenantId = $tenantGuid.Guid

$clientGuid = [guid]::Empty
if (-not [guid]::TryParse($AadAppClientId, [ref]$clientGuid)) {
    throw "AadAppClientId '$AadAppClientId' is not a valid GUID."
}
$AadAppClientId = $clientGuid.Guid

if ($AadAppId) {
    $appGuid = [guid]::Empty
    if (-not [guid]::TryParse($AadAppId, [ref]$appGuid)) {
        throw "AadAppId '$AadAppId' is not a valid GUID."
    }
    $AadAppId = $appGuid.Guid
}

$adminUri = $null
if (-not [uri]::TryCreate($SpoAdminUrl, [UriKind]::Absolute, [ref]$adminUri) -or $adminUri.Scheme -ne 'https') {
    throw "SpoAdminUrl '$SpoAdminUrl' must be an absolute https URL, for example https://contoso-admin.sharepoint.com."
}
$SpoAdminUrl = $SpoAdminUrl.TrimEnd('/')

if ([string]::IsNullOrWhiteSpace($ResourceGroupName)) {
    $ResourceGroupName = "rg-3icore-$CustomerCode-prod"
}

$bicepPath = Join-Path $PSScriptRoot 'main.bicep'
if (-not (Test-Path -Path $bicepPath)) {
    throw "Bicep template not found at '$bicepPath'."
}

$paramFile = $null

try {
    Write-Host ''
    Write-Host '==============================================================' -ForegroundColor Cyan
    Write-Host ' 3iCore backend - Azure resource deployment' -ForegroundColor Cyan
    Write-Host '==============================================================' -ForegroundColor Cyan
    Write-Host " Customer code : $CustomerCode"
    Write-Host " Resource group: $ResourceGroupName"
    Write-Host " Location      : $Location"
    Write-Host ''

    Write-Host '[1/5] Pre-flight checks' -ForegroundColor Cyan

    $azCommand = Get-Command az -ErrorAction SilentlyContinue
    if (-not $azCommand) {
        throw "Azure CLI (az) was not found on PATH. Install it from https://learn.microsoft.com/cli/azure/install-azure-cli, then run: az login"
    }

    $accountJson = (& az account show --query '{subscriptionId:id,subscriptionName:name,tenantId:tenantId,user:user.name}' -o json 2>$null) -join [Environment]::NewLine
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($accountJson)) {
        throw "You are not signed in to Azure CLI. Run: az login --tenant $TenantId"
    }
    $account = $accountJson | ConvertFrom-Json

    Write-Host "      Subscription : $($account.subscriptionName) ($($account.subscriptionId))"
    Write-Host "      Signed in as : $($account.user)"
    if ($account.tenantId -ne $TenantId) {
        Write-Warning "You are signed in to tenant $($account.tenantId), but -TenantId is $TenantId."
        Write-Warning "That is expected only when the app registration lives in a different tenant from the subscription."
        Write-Warning "Otherwise run: az login --tenant $TenantId"
    }

    & az bicep version *> $null
    if ($LASTEXITCODE -ne 0) {
        Write-Host '      Bicep CLI not found; installing it with az bicep install...' -ForegroundColor Yellow
        & az bicep install
        Assert-AzSuccess 'az bicep install'
    }

    Write-Host '      Compiling main.bicep...'
    & az bicep build --file $bicepPath --stdout | Out-Null
    Assert-AzSuccess 'Bicep compilation'
    Write-Host '      Pre-flight checks passed.' -ForegroundColor Green

    Write-Host '[2/5] Creating resource group' -ForegroundColor Cyan
    $resourceGroupTags = @{
        customer    = $CustomerCode
        workload    = '3icore'
        environment = 'prod'
    }
    foreach ($key in $Tags.Keys) {
        $resourceGroupTags[$key] = $Tags[$key]
    }
    $tagArguments = @($resourceGroupTags.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" })

    & az group create --name $ResourceGroupName --location $Location --tags @tagArguments --output none
    Assert-AzSuccess 'Resource group creation'
    Write-Host "      Resource group '$ResourceGroupName' is ready." -ForegroundColor Green

    Write-Host '[3/5] Deploying Azure resources (typically 10-20 minutes)' -ForegroundColor Cyan

    $paramFile = Join-Path ([System.IO.Path]::GetTempPath()) ("3icore-{0}-{1}.parameters.json" -f $CustomerCode, [guid]::NewGuid().ToString('N'))
    $parameterPayload = @{
        '$schema'      = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#'
        contentVersion = '1.0.0.0'
        parameters     = @{
            customerCode   = @{ value = $CustomerCode }
            location       = @{ value = $Location }
            tenantId       = @{ value = $TenantId }
            spoAdminUrl    = @{ value = $SpoAdminUrl }
            termStoreId    = @{ value = $TermStoreId }
            aadAppClientId = @{ value = $AadAppClientId }
            aadAppId       = @{ value = $AadAppId }
            searchSku      = @{ value = $SearchSku }
            tags           = @{ value = $Tags }
        }
    }
    $parameterPayload | ConvertTo-Json -Depth 8 | Set-Content -Path $paramFile -Encoding utf8

    $deploymentName = "3icore-$CustomerCode-$(Get-Date -Format 'yyyyMMddHHmmss')"
    & az deployment group create `
        --resource-group $ResourceGroupName `
        --name $deploymentName `
        --template-file $bicepPath `
        --parameters "@$paramFile" `
        --output none
    Assert-AzSuccess 'Resource deployment'
    Write-Host '      Azure resources deployed.' -ForegroundColor Green

    Write-Host '[4/5] Reading deployment outputs' -ForegroundColor Cyan
    $outputsJson = (& az deployment group show --resource-group $ResourceGroupName --name $deploymentName --query properties.outputs -o json) -join [Environment]::NewLine
    Assert-AzSuccess 'Reading deployment outputs'
    $outputs = $outputsJson | ConvertFrom-Json

    $functionAppName = Get-OutputValue -Outputs $outputs -Name 'functionAppName'
    $functionAppHostName = Get-OutputValue -Outputs $outputs -Name 'functionAppHostName'
    $searchServiceName = Get-OutputValue -Outputs $outputs -Name 'searchServiceName'
    $storageAccountName = Get-OutputValue -Outputs $outputs -Name 'storageAccountName'
    $keyVaultName = Get-OutputValue -Outputs $outputs -Name 'keyVaultName'
    $keyVaultUri = Get-OutputValue -Outputs $outputs -Name 'keyVaultUri'
    $appInsightsName = Get-OutputValue -Outputs $outputs -Name 'appInsightsName'
    $principalId = Get-OutputValue -Outputs $outputs -Name 'principalId'

    Write-Host ''
    Write-Host 'Deployment outputs' -ForegroundColor Cyan
    Write-Host "  Function App      : $functionAppName"
    Write-Host "  Function hostname : $functionAppHostName"
    Write-Host "  AI Search         : $searchServiceName"
    Write-Host "  Storage account   : $storageAccountName"
    Write-Host "  Key Vault         : $keyVaultName"
    Write-Host "  Key Vault URI     : $keyVaultUri"
    Write-Host "  App Insights      : $appInsightsName"
    Write-Host "  Managed identity  : $principalId"
    Write-Host ''

    Write-Host '==============================================================' -ForegroundColor Cyan
    Write-Host ' Managed identity principal ID' -ForegroundColor Cyan
    Write-Host "   $principalId" -ForegroundColor Green
    Write-Host ' Pass this value to infra/grant-backend-permissions.ps1 (-PrincipalId).'
    Write-Host '==============================================================' -ForegroundColor Cyan
    Write-Host ''

    Write-Host '[5/5] Next manual steps' -ForegroundColor Cyan
    Write-Host ''

    Write-Host '  1. Grant the managed identity its app-only SharePoint/Graph roles.' -ForegroundColor Yellow
    Write-Host '     Requires Cloud Application Administrator, Global Administrator or'
    Write-Host '     Privileged Role Administrator in the customer tenant.'
    Write-Host "       pwsh ./infra/grant-backend-permissions.ps1 -PrincipalId $principalId -CustomerCode $CustomerCode"
    Write-Host '     There is no Entra portal UI for managed-identity app roles; the script is the supported path.'
    Write-Host ''

    Write-Host '  2. Deploy the SPFx package, then approve its API access request.' -ForegroundColor Yellow
    Write-Host "     SharePoint admin center -> Advanced -> API access -> approve the request for '3iCore Backend - $CustomerCode'."
    Write-Host ''

    $publishSnippet = @'
  3. Publish the code in Release configuration (deployment-guide section 7).
     Debug builds contain NO timer functions.
       dotnet publish 3iCore_BE/TriCore.csproj -c Release -o ./publish
       Compress-Archive -Path ./publish/* -DestinationPath ./publish.zip -Force
       az functionapp deployment source config-zip -g <rg> -n <functionApp> --src ./publish.zip
'@
    Write-Host (($publishSnippet -replace '<rg>', $ResourceGroupName) -replace '<functionApp>', $functionAppName) -ForegroundColor Yellow
    Write-Host ''

    $tableQueueSnippet = @'
  4. Create the 7 tables and 5 queues (deployment-guide section 3.8).
     Requires Storage Table Data Contributor + Storage Queue Data Contributor.
     $ST = "<storage>"
     $tables = @(
       "ts3icoreorg", "ts3icoredocssites", "ts3icorepageinfo", "ts3icorepolicies",
       "ts3icoremylinks", "ts3icoremycollections", "ts3icoretermlabels"
     )
     foreach ($t in $tables) {
       az storage table create --name $t --account-name $ST --auth-mode login -o none
     }
     $queues = @(
       "process-docsite", "process-docsite-library", "process-docsite-library-changes",
       "process-doc-files", "index-org-item"
     )
     foreach ($q in $queues) {
       az storage queue create --name $q --account-name $ST --auth-mode login -o none
     }
'@
    Write-Host ($tableQueueSnippet -replace '<storage>', $storageAccountName) -ForegroundColor Yellow
    Write-Host ''

    $indexSnippet = @'
  5. Refresh the search indexes, then verify (deployment-guide section 8).
     These calls are destructive (drop and recreate the index).
       $base  = "https://<host>/api"
       $token = az account get-access-token --resource "api://<clientId>" --query accessToken -o tsv
       $h = @{ Authorization = "Bearer $token" }
       Invoke-RestMethod -Method Post -Uri "$base/v1/files/index/refresh"   -Headers $h
       Invoke-RestMethod -Method Post -Uri "$base/v1/content/index/refresh" -Headers $h
       Invoke-RestMethod -Method Post -Uri "$base/v1/org/index/refresh"     -Headers $h
       Invoke-RestMethod -Method Get  -Uri "$base/v1/search/setup/verify"   -Headers $h | ConvertTo-Json -Depth 5
     Expect "allPassed": true. If 401/403, check RBAC propagation, the token audience
     and whether the tenant has consented to the api://<clientId> scope.
'@
    Write-Host ((($indexSnippet -replace '<host>', $functionAppHostName) -replace '<clientId>', $AadAppClientId)) -ForegroundColor Yellow
    Write-Host ''

    Write-Host '  Also required: add the SharePoint origin to CORS (deployment-guide section 6).' -ForegroundColor Yellow
    Write-Host "       az functionapp cors add -g $ResourceGroupName -n $functionAppName --allowed-origins https://<tenant>.sharepoint.com"
    Write-Host ''

    Write-Host 'Done. Re-running this script is safe; Bicep is declarative.' -ForegroundColor Green
    Write-Host ''
}
finally {
    if ($paramFile -and (Test-Path -Path $paramFile)) {
        Remove-Item -Path $paramFile -Force -ErrorAction SilentlyContinue
    }
}
