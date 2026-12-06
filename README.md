# 3iCore Backend — Deployment Kit

Everything needed to deploy the **3iCore backend** into a customer's Azure subscription and
Microsoft 365 tenant. The kit is infrastructure-as-code plus setup scripts — no application
source code is included or required.

What gets deployed:

- **Azure Functions** app (Flex Consumption, .NET 10 isolated) — the 3iCore backend API
- **Azure AI Search** — 4 search indexes (`ix-3icore-*`)
- **Azure Storage** — tables and queues used by the indexing pipeline
- **Azure Key Vault** — secrets
- **Application Insights** — monitoring
- **Managed identity** with all RBAC roles and Entra app-only permissions wired (keyless —
  no certificates, no stored secrets for backend authentication)
- **Entra app registration** exposing the API scope used by the 3iCore SPFx frontend

## Prerequisites

| Requirement | Notes |
|---|---|
| PowerShell 7+ | `pwsh` |
| Azure CLI (`az`) | logged in to the customer's subscription (`az login`) |
| Microsoft.Graph PowerShell SDK | installed by the scripts on first run |
| Azure role | Contributor (or Owner) on the target subscription/resource group |
| Entra role | Cloud Application Administrator, Global Admin, or Privileged Role Administrator — needed to create the app registration and grant app-only permissions |

## Quick start

```powershell
# 1. Create the frontend API app registration (prints the clientId)
pwsh ./infra/setup-entra-app.ps1 -CustomerCode contoso -TenantId <customer-tenant-guid>

# 2. Deploy all Azure resources (prints the managed identity principal ID)
pwsh ./infra/deploy.ps1 -CustomerCode contoso -TenantId <customer-tenant-guid> `
  -SpoAdminUrl https://contoso-admin.sharepoint.com -AadAppClientId <clientId-from-step-1>

# 3. Grant the managed identity its SharePoint/Graph app-only permissions
pwsh ./infra/grant-backend-permissions.ps1 -PrincipalId <principalId-from-step-2>
```

Then, remaining manual steps (detailed in the guide):

1. Publish the backend package to the new Function App — download the latest
   `functionapp.zip` from this repo's **Releases** and run
   `az functionapp deployment source config-zip -g <resource-group> -n <function-app> --src functionapp.zip`
2. Approve the SPFx API permission request: SharePoint admin center → **Advanced → API access**
   (after the 3iCore SPFx package is deployed to the tenant)
3. Create the storage tables/queues and refresh the search indexes (guide §8)
4. Configure CORS on the Function App for the SharePoint origin

## Documentation

- **[docs/deployment-guide.md](docs/deployment-guide.md)** — the full step-by-step guide,
  including the manual (portal-only) path, verification checklist, and per-customer checklist
- **[infra/README.md](infra/README.md)** — script parameters, the `permissions.json`
  permission set, and the certificate-fallback option

## Notes

- Everything is idempotent — re-running any script is safe.
- Permission set is declarative: edit `infra/permissions.json` before running step 3 if your
  agreement with 3ionix specifies a reduced set.
- Issues with the kit itself: contact your 3ionix representative.
