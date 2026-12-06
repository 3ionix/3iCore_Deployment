# infra — per-customer infrastructure as code

This folder is the automated path for a **single customer** deployment of the 3iCore backend. It creates the same resources described in [`docs/deployment-guide.md`](../docs/deployment-guide.md) and leaves only the steps that cannot be expressed in ARM/Bicep (the frontend API app registration, SPFx approval, code publish, table/queue creation and index initialization) to the operator.

The backend authenticates Graph and SharePoint with the Function App's **system-assigned managed identity**. A certificate is an opt-in fallback only (`BackendAuthMode.cs` selects it when `AADAppId`, `TenantId` and a certificate reference are all configured). The Entra app registration in this folder exposes the `api://<clientId>` API scope the SPFx frontend calls and requests the delegated permissions from `permissions.json` — it has no certificate and no app-only permissions.

| File | Purpose |
| --- | --- |
| `main.bicep` | Resource-group-scoped Bicep: storage, Azure AI Search, Key Vault (RBAC model), Log Analytics, Application Insights, Flex Consumption Function App, app settings and the six managed-identity role assignments. |
| `main.parameters.example.json` | Example ARM parameters for a customer named `contoso`. Copy it to `main.parameters.json` if you deploy with `az deployment group create` directly. The real file is gitignored. |
| `deploy.ps1` | Pre-flight checks, resource-group creation, Bicep deployment, output summary (including the managed identity principal ID) and the exact remaining manual commands. |
| `permissions.json` | Single source of truth for the customer's Graph/SharePoint permission set. Application permissions are assigned to the managed identity; delegated permissions are requested on the app registration. |
| `setup-entra-app.ps1` | Creates (idempotently) the single-tenant app registration that exposes the SPFx API: identifier URI `api://<appId>` and the `user_impersonation`/`access_as_user` scopes. Adds the **delegated** permissions from `permissions.json` to the registration's `requiredResourceAccess`. Prints the client ID. |
| `grant-backend-permissions.ps1` | Assigns every **application** app role from `permissions.json` to the Function App's managed identity. Idempotent; script-only because the Entra portal has no UI for managed-identity app roles. |
| `.gitignore` | Keeps real customer parameter files, optional certificate files (fallback only) and publish artifacts out of git. |

Azure AI Search keeps local (API-key) authentication enabled for the SPFx frontend and also enables Microsoft Entra authentication (`aadOrApiKey`), so the Function App's managed identity can use the RBAC roles assigned by the template. No `AzureWebJobsStorage` connection string or `SearchKey` is ever written to app settings.

## Permission set (`permissions.json`)

`permissions.json` is the single source of truth for the Graph and SharePoint permissions. Both scripts read it by default from their own folder; pass `-PermissionsFile <path>` to use a different file. Missing roles/scopes are reported together and fail the run instead of being silently skipped.

| Resource app | Application permissions → Function App managed identity | Delegated permissions → app registration |
| --- | --- | --- |
| Microsoft Graph — `00000003-0000-0000-c000-000000000000` | `Files.Read.All`, `Group.ReadWrite.All`, `Mail.Send`, `Sites.FullControl.All`, `Sites.ReadWrite.All`, `Tasks.ReadWrite.All`, `User.Read.All` | `User.Read` (no admin consent required) |
| Office 365 SharePoint Online — `00000003-0000-0ff1-ce00-000000000000` | `Sites.FullControl.All`, `TermStore.ReadWrite.All`, `User.Read.All` | — |

Application permissions are granted to the managed identity (`grant-backend-permissions.ps1`). Delegated permissions are requested on the frontend-facing app registration (`setup-entra-app.ps1`) and are **not** added to the managed identity. The scripts never request admin consent for the delegated `User.Read`.

## Prerequisites

- PowerShell 7 (`pwsh`) and the Microsoft Graph PowerShell SDK (`setup-entra-app.ps1` and `grant-backend-permissions.ps1` install `Microsoft.Graph.Authentication` / `Microsoft.Graph.Applications` into the CurrentUser scope on first use).
- Azure CLI (`az`) installed and signed in: `az login` (the deploy script installs the Bicep CLI on first use with `az bicep install`).
- **Contributor** (or **Owner** / **User Access Administrator**) on the target subscription or resource group.
- **Application Administrator** in the customer tenant for `setup-entra-app.ps1`.
- **Cloud Application Administrator**, **Global Administrator** or **Privileged Role Administrator** in the customer tenant for `grant-backend-permissions.ps1`.
- SharePoint Administrator to read the admin URL and to approve the SPFx API request.

## The happy path

Three commands, in this order. Each prints the value the next one needs:

```powershell
# 1. Frontend API app registration (prints the client ID)
pwsh ./infra/setup-entra-app.ps1 `
  -CustomerCode contoso `
  -TenantId 00000000-0000-0000-0000-000000000000

# 2. Azure resources (pass the client ID printed by step 1; prints the managed identity principal ID)
pwsh ./infra/deploy.ps1 `
  -CustomerCode contoso `
  -TenantId 00000000-0000-0000-0000-000000000000 `
  -SpoAdminUrl https://contoso-admin.sharepoint.com `
  -AadAppClientId 11111111-1111-1111-1111-111111111111

# 3. Grant the managed identity its app-only SharePoint/Graph roles (pass the principal ID printed by step 2)
pwsh ./infra/grant-backend-permissions.ps1 `
  -PrincipalId 22222222-2222-2222-2222-222222222222 `
  -CustomerCode contoso
```

`setup-entra-app.ps1` creates the app registration by display name (`3iCore Backend - <customer>`) and reuses it on re-runs. It creates no certificate and no app-only permissions; besides the SPFx API scope it requests the delegated permissions from `permissions.json` (Graph `User.Read`).

`deploy.ps1` creates the resource group first (default `rg-3icore-<customer>-prod`), compiles `main.bicep`, deploys it, and prints the outputs plus numbered next steps. Re-running is safe: the Bicep deployment is declarative and the role-assignment names are deterministic.

`grant-backend-permissions.ps1` accepts either `-PrincipalId`, or `-FunctionAppName` plus `-ResourceGroupName` (it then reads the principal ID with `az functionapp identity show`). It reads the application permissions from `permissions.json`, resolves the role GUIDs from the resource service principals, reports missing roles together, and skips assignments that already exist. One `Sites.FullControl.All` assignment covers both SharePoint hosts (site and tenant-admin) because they share the same resource app; `TermStore.ReadWrite.All` is resolved on the same SharePoint resource principal.

`main.bicep` appends a short unique hash to the storage account name to stay within the 24-character limit and remain globally unique (for example `st3icorecontosoprodab12c`). Always use the `storageAccountName` output printed by `deploy.ps1` in the remaining manual commands instead of assuming the exact name from the guide.

Using an ARM parameter file instead of the script arguments:

```powershell
Copy-Item ./infra/main.parameters.example.json ./infra/main.parameters.json
# edit the values, then:
az deployment group create -g rg-3icore-contoso-prod `
  --template-file ./infra/main.bicep `
  --parameters ./infra/main.parameters.json
```

### Certificate fallback (special cases)

Managed identity is the default. Setting `aadAppId` (the app registration that owns the certificate), `tenantId`, **and** either the `VaultCertName` or `Thumbprint` app setting switches the backend to certificate mode — useful for local development with a certificate or for tenants where app-only consent for a managed identity is not possible. `BackendAuthMode.cs` holds the exact rule. The template emits `AADAppId` and `TenantId` only when both are supplied; add `VaultCertName` to the app settings afterwards and store the password-free PFX in Key Vault.

## What remains manual

After the three scripts, complete these (all are also printed or referenced by `deploy.ps1`):

1. **SPFx API approval** — deploy the package, then approve the request in SharePoint admin center → Advanced → API access. The `webApiPermissionRequests.resource` value must match the app display name exactly (`3iCore Backend - <customer>`).
2. **Publish the code in Release** — `dotnet publish -c Release`; Debug builds contain no timer functions.
3. **Tables and queues** — 7 tables and 5 queues per deployment-guide §3.8.
4. **Search index initialization** — the three destructive `*/index/refresh` calls, then `GET v1/search/setup/verify` must return `"allPassed": true` (deployment-guide §8).
5. **CORS** — allow `https://<tenant>.sharepoint.com` (and any custom frontend origin).

`main.bicep` intentionally does **not** create the `ix-3icore-policies` index (no endpoint creates it; see deployment-guide caveat 4). The manual guide remains the authoritative reference for those caveats and for the full verification checklist.

## Deploying directly with Bicep

`main.bicep` is resource-group scoped, so the resource group must exist first:

```powershell
az group create -n rg-3icore-contoso-prod -l swedencentral
az deployment group create -g rg-3icore-contoso-prod `
  --template-file ./infra/main.bicep `
  --parameters customerCode=contoso tenantId=<tenant-guid> `
               spoAdminUrl=https://contoso-admin.sharepoint.com `
               aadAppClientId=<client-id>
```

`aadAppId` is optional and only for the certificate fallback; leave it empty (and do not add a `VaultCertName` app setting) for managed identity. `grant-backend-permissions.ps1` must still run afterwards — Microsoft Entra app roles are not assignable from this Bicep template.

## Authoritative reference

This folder mirrors [`docs/deployment-guide.md`](../docs/deployment-guide.md); when the two disagree, the deployment guide wins. The guide remains the complete manual path for portal-only deployments, teardown, permissions and known caveats.
