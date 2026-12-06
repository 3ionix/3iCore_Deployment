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

1. **Backend code:** 3ionix deploys it to your Function App (managed), or provides
   `functionapp.zip` privately — deploy it with
   `az functionapp deployment source config-zip -g <resource-group> -n <function-app> --src functionapp.zip`
2. Approve the SPFx API permission request: SharePoint admin center → **Advanced → API access**
   (after the 3iCore SPFx package is deployed to the tenant)
3. Create the storage tables/queues and refresh the search indexes (guide §8)
4. Configure CORS on the Function App for the SharePoint origin

## Deploy with GitHub Actions (recommended for repeated deployments)

`.github/workflows/deploy.yml` provisions the **infrastructure only** from a GitHub
Actions runner. It authenticates with **OpenID Connect** — no Azure client secret is
stored in GitHub. The workflow summary prints the deployment outputs and the remaining
manual steps, including how the backend code is delivered.

### 1. Fork this repository

Fork it into your own GitHub organization (or import it) and use the fork's **Actions**
tab. The kit contains infrastructure and documentation only; the backend package is
distributed privately by 3ionix, not through this repository or its Releases.

### 2. Create the Azure identity for OIDC (one time)

1. Create (or reuse) an app registration in the tenant that owns the target subscription.
2. Add a **Federated credential**: issuer `https://token.actions.githubusercontent.com`,
   subject `repo:contoso/3iCore_Deployment:environment:production` (use your own
   org/repo and Environment name).
3. Assign it **Contributor** on the target subscription or resource group. For the
   optional table/queue step, also grant **Storage Table Data Contributor** and
   **Storage Queue Data Contributor** on the storage account.
4. Create a GitHub **Environment** (for example `production`) and add these
   **environment secrets** (not repository secrets):

| Secret | Value |
|---|---|
| `AZURE_CLIENT_ID` | App registration (client) ID |
| `AZURE_TENANT_ID` | Tenant ID of the subscription |
| `AZURE_SUBSCRIPTION_ID` | Target subscription ID |

See [Use GitHub Actions to connect to Azure](https://learn.microsoft.com/en-us/azure/developer/github/connect-from-azure).

### 3. Run the Entra scripts manually (one time per customer)

The Entra scripts need privileged Graph consent and stay manual: run
`setup-entra-app.ps1` before the first deployment (it prints `aadAppClientId`), then
`grant-backend-permissions.ps1` after it with the principal ID from the workflow summary.

### 4. Run the workflow

**Actions → Deploy 3iCore backend (customer self-service) → Run workflow.** Required
inputs: the GitHub Environment, `customerCode`, `tenantId`, `spoAdminUrl` and
`aadAppClientId`. The resource group defaults to `rg-3icore-<customerCode>-prod`.
For multiple customers, use one Environment per customer so each target has its own
federated credential, secrets and approval rules.

## Documentation

- **[docs/how-deployment-works.md](docs/how-deployment-works.md)** — the mental model:
  how per-customer auth, inputs, and app settings fit together (read this first)
- **[docs/deployment-guide.md](docs/deployment-guide.md)** — the full step-by-step guide,
  including the manual (portal-only) path, verification checklist, and per-customer checklist
- **[infra/README.md](infra/README.md)** — script parameters, the `permissions.json`
  permission set, and the certificate-fallback option

## Notes

- Everything is idempotent — re-running any script is safe.
- Permission set is declarative: edit `infra/permissions.json` before running step 3 if your
  agreement with 3ionix specifies a reduced set.
- Issues with the kit itself: contact your 3ionix representative.
