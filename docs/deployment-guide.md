# 3iCore Backend — Deployment Guide (per customer)

Step-by-step deployment of the 3iCore backend for **one customer**. This is an ISV deployment: the same application is deployed many times, once per customer tenant, into a subscription the customer (or the partner operating for them) owns. Follow the sections in order; each section ends in a state the next section depends on.

All names used below come from `docs/api-reference.md` and the source tree (`3iCore_BE/Models/AppSettings.cs`, `3iCore_BE/Models/FunctionNames.cs`, `3iCore_BE/Program.cs`, `3iCore_BE/host.json`, `3iCore_BE/Connections/*`). App setting names are case-sensitive on the Linux host — copy them verbatim.

---

## 0. Overview & architecture

The backend is an Azure Functions v4 **isolated-worker .NET 10** application (`3iCore_BE/TriCore.csproj`, assembly `TriCore`) that indexes one customer's SharePoint Online content into that customer's own Azure AI Search service, and serves versioned HTTP APIs to the 3iCore SPFx frontend. Every HTTP trigger is declared `AuthorizationLevel.Anonymous`; authentication is enforced in worker middleware that validates Microsoft Entra ID bearer tokens issued by the customer's tenant. All Azure data-plane access is **keyless** (managed identity + RBAC), and the SharePoint/Graph app-only credential is the Function App's **system-assigned managed identity** (a certificate in Key Vault remains an opt-in fallback). The deployment unit is **one complete set of resources per customer** — nothing is shared between customers (no shared search service, storage account, Key Vault or app registration).

- **Azure Functions** — .NET 10, isolated worker, Functions runtime v4. 30 HTTP functions (`v1/...` routes) + 5 queue triggers (`Q_*`) + 3 timer triggers (`T_*`, Release builds only).
- **Azure AI Search** — 4 indexes: `ix-3icore-files`, `ix-3icore-org`, `ix-3icore-content`, `ix-3icore-policies`; shared synonym map `3icore-synonyms`; suggester `sg` on the files index.
- **Storage account** — used by the Functions host *and* by the application: 7 tables (`ts3icoreorg`, `ts3icoredocssites`, `ts3icorepageinfo`, `ts3icorepolicies`, `ts3icoremylinks`, `ts3icoremycollections`, `ts3icoretermlabels`) and 5 queues (`process-docsite`, `process-docsite-library`, `process-docsite-library-changes`, `process-doc-files`, `index-org-item`).
- **Key Vault** — holds the optional `AZ-FN-KEY` / `AZ-Search-API-KEY` secrets read by `GET v1/secrets`, and (certificate fallback only) the PFX as a base64 secret (`3icore-spo-cert`).
- **Application Insights** — telemetry; connection string is passed to the Function App as `APPLICATIONINSIGHTS_CONNECTION_STRING`.
- **Entra ID app registration** — one app registration per customer tenant that **exposes the API** (`api://<clientId>`) with the scopes the SPFx frontend requests. It needs no certificate and no app-only permissions: the backend's app-only SharePoint/Graph access is granted to the Function App's managed identity instead (§5.3).

**Certificate fallback.** Managed identity is the default. Certificate mode exists for special cases (for example local development with a certificate, or a tenant where app-only consent for a managed identity is not possible). `3iCore_BE/Connections/BackendAuthMode.cs` holds the exact rule: certificate mode is selected only when `AADAppId` **and** `TenantId` **and** a certificate reference (`Thumbprint` or `VaultCertName`) are all configured; anything else uses managed identity.

---

## 1. Prerequisites

### 1.1 Tools

- [ ] Azure CLI (`az`) — for the CLI paths. `az login` against the customer subscription before starting.
- [ ] .NET 10 SDK — to build/publish (`dotnet --list-sdks` must show a `10.x` SDK).
- [ ] Azure Functions Core Tools v4 — for `func azure functionapp publish` (`func --version`).
- [ ] PowerShell 7 + Microsoft Graph PowerShell SDK — only for the `infra/*.ps1` scripts, which install `Microsoft.Graph.Authentication` / `Microsoft.Graph.Applications` on demand. The manual portal path needs neither.
- [ ] (Optional) Certificate tooling — only for the certificate fallback: Windows PowerShell 5.1+/PowerShell 7 (`New-SelfSignedCertificate`, `Export-PfxCertificate`) or OpenSSL.
- [ ] (Optional) Visual Studio 2022+ with the Azure development workload — publish path A in §7.

Portal-only path: every step in §3–§6 has a portal route; the `az` line is an alternative, not a requirement. The build/publish step (§7) always needs a tool (VS or Core Tools).

### 1.2 Permissions

| Task | Minimum role | Scope |
| --- | --- | --- |
| Create resources, assign RBAC | **Contributor** on the subscription (or on a dedicated resource group); **Owner** or **User Access Administrator** if you cannot assign roles yourself | Subscription / resource group |
| Create the frontend API app registration (§5.1–5.2) | **Application Administrator** | Customer tenant (Entra ID) |
| Assign app-only SharePoint/Graph app roles to the Function App managed identity (§5.3) | **Cloud Application Administrator**, **Global Administrator** or **Privileged Role Administrator** | Customer tenant (Entra ID) |
| Read the SharePoint tenant URL, admin URL, term store ID | **SharePoint Administrator** | Customer SharePoint tenant |
| Approve SPFx API permission requests | **SharePoint Administrator** or **Global Administrator** | SharePoint admin center |
| Write Key Vault secrets (certificate fallback or `v1/secrets` values) | **Key Vault Secrets Officer** on the vault | Key Vault |
| Pre-create tables/queues with `--auth-mode login` | **Storage Table Data Contributor** + **Storage Queue Data Contributor** | Storage account |

### 1.3 Information to collect up front

Fill in before you start; every later step reads from this table.

| Item | Value for this deployment |
| --- | --- |
| Customer name (short, lowercase, no spaces — used in every resource name) | |
| Azure subscription (name / ID) | |
| Azure region (one region for all resources, e.g. `swedencentral`) | |
| Customer M365 tenant ID (directory ID, GUID) | |
| Customer tenant name (`<tenant>`) | |
| SharePoint Online tenant URL (`https://<tenant>.sharepoint.com`) | |
| SharePoint admin URL (`https://<tenant>-admin.sharepoint.com`) | |
| Term store ID (optional; leave blank for the default site collection term store) | |
| App registration client ID (filled in during §5) | |
| Function App managed identity principal (object) ID (filled in during §3.7; also printed by `deploy.ps1`) | |
| Function App hostname (filled in during §3) | |

---

## 2. Naming convention for resources

Replace `<customer>` with the short customer name from §1.3. Keep one naming scheme across environments; the `-prod` suffix is what distinguishes production from any future non-production deployment.

| Resource | Name | Rules / notes |
| --- | --- | --- |
| Resource group | `rg-3icore-<customer>-prod` | ≤90 chars, letters/digits/`._()-` |
| Function App | `func-3icore-<customer>-prod` | **Globally unique**, ≤60 chars, alphanumerics and hyphens. Default hostname: `func-3icore-<customer>-prod.azurewebsites.net` |
| Storage account | `st3icore<customer>prod` | **Globally unique**, 3–24 chars, **lowercase letters and digits only** (no hyphens/underscores) → `<customer>` may be at most 12 chars here. Used by the Functions host **and** by application data (tables + queues) |
| Azure AI Search | `srch-3icore-<customer>-prod` | **Globally unique**, ≤60 chars, lowercase letters/digits/hyphens, no leading/trailing hyphen |
| Key Vault | `kv-3icore-<customer>-prod` | **Globally unique**, 3–24 chars, must start with a letter, alphanumerics and hyphens, no trailing hyphen → `<customer>` may be at most 9 chars here |
| Application Insights | `appi-3icore-<customer>-prod` | ≤255 chars |
| Entra app registration | `3iCore Backend - <customer>` | Tenant-unique display name; exposes the frontend API. **This exact string must match `resource` in the SPFx package's `webApiPermissionRequests`** (see §5.4) |
| Key Vault certificate secret | `3icore-spo-cert` | **Certificate fallback only** (leave unset for managed identity). 1–127 chars, alphanumerics and hyphens; value is the **base64-encoded PFX** |

If the customer name is too long for the storage account or Key Vault, shorten it consistently (e.g. `contoso-eu` → `contosoeu`) and record the abbreviation in §1.3. Do not vary the abbreviation between resources.

---

## 3. Step-by-step: Azure resources

> **Automated path (`infra/`).** If you use the infrastructure-as-code scripts, most of sections 3–6 (Azure resources, RBAC, the frontend API registration and app settings) are handled for you: run `infra/setup-entra-app.ps1` first (prints the client ID), then `infra/deploy.ps1` (prints the managed identity principal ID), then `infra/grant-backend-permissions.ps1` (assigns the app-only SharePoint/Graph roles to that identity, §5.3). The manual leftovers in these sections are §3.8 (tables/queues), the CORS entry in §6 and §5.4 (SPFx API approval); `deploy.ps1` prints the exact commands. Continue at §7. The manual steps below remain the authoritative reference.

Create everything in **one region** and in the same subscription. Portal paths are given for the current Azure portal; the `az` line is the equivalent.

### 3.1 Create the resource group

Portal: **Resource groups → Create** → Subscription, Resource group name `rg-3icore-<customer>-prod`, Region.

- [ ] Resource group `rg-3icore-<customer>-prod` created.

```bash
az group create -n rg-3icore-<customer>-prod -l <region>
```

### 3.2 Create the storage account

Portal: **Storage accounts → Create** → Basics: Subscription, Resource group, Storage account name `st3icore<customer>prod`, Region, Performance **Standard**, Redundancy **LRS** (or GRS per customer policy); Advanced: *Allow Blob anonymous access* = **Disabled**.

- [ ] Storage account `st3icore<customer>prod` created.

This single account is both the **Functions host storage** (triggers, timers, deployment package on Flex Consumption) and the **application data store** (all `ts3icore*` tables and all queues). Do not create a second account.

```bash
az storage account create -n st3icore<customer>prod -g rg-3icore-<customer>-prod -l <region> \
  --sku Standard_LRS --kind StorageV2 --allow-blob-public-access false --min-tls-version TLS1_2
```

### 3.3 Create Azure AI Search

Portal: **Create a resource → AI Search → Create** → Subscription, Resource group, Service name `srch-3icore-<customer>-prod`, Location, Pricing tier **Basic** (minimum).

- [ ] AI Search `srch-3icore-<customer>-prod` created on **Basic** or higher.

Requirements and constraints:
- The **Free** tier does **not** support the semantic ranker. The content index is created with the semantic configuration **`Content semantic`** (title `Header`; content `Header`, `Body`; keywords `KeyWords`), so Free is not usable.
- Semantic ranker: leave the **Free** semantic plan selected (one semantic configuration per service is included on Basic and above). Do not enable the Standard semantic plan unless the customer's query volume requires it.
- Basic tier supports 15 indexes and 2 GB — sufficient for the four `ix-3icore-*` indexes.

```bash
az search service create -n srch-3icore-<customer>-prod -g rg-3icore-<customer>-prod -l <region> --sku basic
```

### 3.4 Create the Key Vault

Portal: **Create a resource → Key Vault → Create** → Basics: Subscription, Resource group, Key vault name `kv-3icore-<customer>-prod`, Region, Pricing tier **Standard**. **Access configuration** tab: Permission model = **Azure role-based access control**.

- [ ] Key Vault `kv-3icore-<customer>-prod` created with **Azure role-based access control** as the permission model.
- [ ] (Decision) *Purge protection*: leave **disabled** if you want to reuse the vault name after teardown; enable it if the customer's policy requires it, accepting that the name stays reserved after deletion.

The RBAC permission model is mandatory for this deployment: the Function App reads secrets through its managed identity, and vault access policies are not consulted when RBAC is enabled.

```bash
az keyvault create -n kv-3icore-<customer>-prod -g rg-3icore-<customer>-prod -l <region> \
  --enable-rbac-authorization true
```

### 3.5 Create Application Insights

Portal: **Create a resource → Application Insights → Create** → Subscription, Resource group, Name `appi-3icore-<customer>-prod`, Region, Resource mode **Workspace-based** (create or select a Log Analytics workspace).

- [ ] Application Insights `appi-3icore-<customer>-prod` created.
- [ ] **Connection string** copied from **Overview** (this is the value for `APPLICATIONINSIGHTS_CONNECTION_STRING` in §6).

```bash
az monitor app-insights component create --app appi-3icore-<customer>-prod \
  -g rg-3icore-<customer>-prod -l <region> --application-type web
az monitor app-insights component show --app appi-3icore-<customer>-prod \
  -g rg-3icore-<customer>-prod --query connectionString -o tsv
```

### 3.6 Create the Function App

Portal: **Create a resource → Function App → Create** → Basics:

| Field | Value |
| --- | --- |
| Subscription / Resource group | as above |
| Function App name | `func-3icore-<customer>-prod` |
| Deploy code or container image | **Code** |
| Runtime stack | **.NET** |
| Version | **10 (LTS), isolated worker model** |
| Region | same region as the other resources |
| Operating system | **Linux** (required by Flex Consumption) |
| Hosting plan / Plan type | **Flex Consumption** (recommended) — or **Premium** (see below) |
| Storage account | existing `st3icore<customer>prod` |
| Application Insights | existing `appi-3icore-<customer>-prod` |
| Deployment storage | existing `st3icore<customer>prod` (a container for deployment packages is created in it) |

- [ ] Function App `func-3icore-<customer>-prod` created.
- [ ] Runtime shows **.NET 10 isolated** and the plan shows **Flex Consumption** (or **Premium**).

Hosting choice:
- **Flex Consumption** (default): scale-to-zero, pay-per-execution. Timer triggers are supported, but a cold start can delay an invocation — if the timers are business-critical and must not be delayed, set **1 always-ready instance** (Function App → **Scale and slots** → always-ready instance count) or use Premium.
- **Premium (EP1)**: always warm; use when the customer requires predictable timer execution or has a minimum-instance policy.

Do **not** choose the classic Consumption plan: it has cold starts, no VNet integration, and no guarantee that the weekly timer runs on time.

```bash
# Flex Consumption — confirm the current flag names with: az functionapp create -h
az functionapp create -g rg-3icore-<customer>-prod -n func-3icore-<customer>-prod \
  --storage-account st3icore<customer>prod \
  --flexconsumption-location <region> \
  --runtime dotnet-isolated --runtime-version 10.0 \
  --functions-version 4 --instance-memory 2048
```

### 3.7 Enable the system-assigned managed identity

Portal: **Function App → Settings → Identity → System assigned → Status = On → Save**, then copy the **Object (principal) ID**.

- [ ] System-assigned managed identity enabled; principal ID recorded: ______________________

```bash
az functionapp identity assign -g rg-3icore-<customer>-prod -n func-3icore-<customer>-prod \
  --query principalId -o tsv
```

### 3.8 Pre-create tables and queues

The application and the queue triggers expect these names to exist. Queues are created lazily by `QueueClientFactory` on first use, but the `*/index/all` and doc-site flows assume their tables exist — create all of them now (idempotent).

Portal: **Storage account → Storage browser → Tables → + Add table** (repeat 7×) and **→ Queues → + Add queue** (repeat 5×).

- [ ] Tables created: `ts3icoreorg`, `ts3icoredocssites`, `ts3icorepageinfo`, `ts3icorepolicies`, `ts3icoremylinks`, `ts3icoremycollections`, `ts3icoretermlabels`.
- [ ] Queues created: `process-docsite`, `process-docsite-library`, `process-docsite-library-changes`, `process-doc-files`, `index-org-item`.

```bash
ST=st3icore<customer>prod
for t in ts3icoreorg ts3icoredocssites ts3icorepageinfo ts3icorepolicies \
         ts3icoremylinks ts3icoremycollections ts3icoretermlabels; do
  az storage table create --name "$t" --account-name "$ST" --auth-mode login -o none
done
for q in process-docsite process-docsite-library process-docsite-library-changes \
         process-doc-files index-org-item; do
  az storage queue create --name "$q" --account-name "$ST" --auth-mode login -o none
done
```

`--auth-mode login` uses your Entra identity, so you need **Storage Table Data Contributor** and **Storage Queue Data Contributor** on the account (see §1.2) — or use the portal.

---

## 4. Step-by-step: RBAC (keyless)

All roles are assigned to the **Function App's system-assigned managed identity** (§3.7). No keys or connection strings are used.

| Resource | Role | Needed for |
| --- | --- | --- |
| Azure AI Search | **Search Index Data Contributor** | document upload/delete (`SearchClient`) |
| Azure AI Search | **Search Service Contributor** | index and synonym-map management, `v1/search/setup/verify` synonym check |
| Storage account | **Storage Table Data Contributor** | table reads/writes |
| Storage account | **Storage Queue Data Contributor** | queue send/receive via `QueueClientFactory` |
| Storage account | **Storage Blob Data Contributor** | Functions host state, timers and Flex deployment package |
| Key Vault | **Key Vault Secrets User** | reading Key Vault secrets (certificate fallback and `AZ-FN-KEY` / `AZ-Search-API-KEY` if used) |
| Key Vault | **Key Vault Certificate User** | certificate fallback only, and only if the PFX is imported as a Key Vault **certificate object** instead of a secret |

Portal path for each assignment: **Resource → Access control (IAM) → + Add → Add role assignment → Job function roles → \<role\> → Next → Members: Managed identity → + Select members → (subscription) → func-3icore-\<customer\>-prod → Select → Review + assign**.

- [ ] Search: `Search Index Data Contributor` → `func-3icore-<customer>-prod`.
- [ ] Search: `Search Service Contributor` → `func-3icore-<customer>-prod`.
- [ ] Storage: `Storage Table Data Contributor` → `func-3icore-<customer>-prod`.
- [ ] Storage: `Storage Queue Data Contributor` → `func-3icore-<customer>-prod`.
- [ ] Storage: `Storage Blob Data Contributor` → `func-3icore-<customer>-prod`.
- [ ] Key Vault: `Key Vault Secrets User` → `func-3icore-<customer>-prod`.
- [ ] (Certificate fallback only) Key Vault: `Key Vault Certificate User` → `func-3icore-<customer>-prod`.
- [ ] (Certificate fallback only) Key Vault: `Key Vault Secrets Officer` → your own account.

```bash
RG=rg-3icore-<customer>-prod
PID=$(az functionapp identity show -g $RG -n func-3icore-<customer>-prod --query principalId -o tsv)
SEARCH_ID=$(az search service show -n srch-3icore-<customer>-prod -g $RG --query id -o tsv)
ST_ID=$(az storage account show -n st3icore<customer>prod -g $RG --query id -o tsv)
KV_ID=$(az keyvault show -n kv-3icore-<customer>-prod -g $RG --query id -o tsv)

for r in "Search Index Data Contributor" "Search Service Contributor"; do
  az role assignment create --assignee-object-id $PID --assignee-principal-type ServicePrincipal --role "$r" --scope "$SEARCH_ID"
done
for r in "Storage Table Data Contributor" "Storage Queue Data Contributor" "Storage Blob Data Contributor"; do
  az role assignment create --assignee-object-id $PID --assignee-principal-type ServicePrincipal --role "$r" --scope "$ST_ID"
done
az role assignment create --assignee-object-id $PID --assignee-principal-type ServicePrincipal --role "Key Vault Secrets User" --scope "$KV_ID"
```

Role assignments can take a few minutes to propagate; §9 verification will fail with 401/403 from Azure while they do.

These are **Azure RBAC** roles on Azure resources. They do not include the SharePoint/Graph **app roles** the backend needs for app-only calls — those are Microsoft Entra app-role assignments on the same managed identity and are covered in §5.3.

---

## 5. Step-by-step: frontend API registration and backend app roles

Everything in this section happens in the **customer's tenant** (`<customer> M365 tenant`), not the partner's.

The app registration created here is **the API the SPFx frontend calls** and holds the delegated permissions from `infra/permissions.json` — it has no certificate and no app-only permissions. The backend's app-only SharePoint/Graph access belongs to the Function App's system-assigned managed identity (§5.3).

### 5.1 Create the app registration

Portal: **Microsoft Entra admin center → Identity → Applications → App registrations → + New registration** → Name `3iCore Backend - <customer>` → Supported account types: **Accounts in this organizational directory only (Single tenant)** → Register.

- [ ] App registration `3iCore Backend - <customer>` created.
- [ ] **Application (client) ID** copied: ______________________
- [ ] **Directory (tenant) ID** confirmed equal to §1.3.

```bash
az ad app create --display-name "3iCore Backend - <customer>" --sign-in-audience AzureADMyTenant \
  --query "{appId:appId, tenant:appOwnerOrganizationId}" -o json
```

### 5.2 Expose an API for the SPFx frontend

Portal: **App registration → Expose an API**.

- [ ] Application ID URI set to `api://<clientId>` (accept the portal suggestion; it is the same value the middleware accepts as an audience).
- [ ] Scope **`user_impersonation`** added: Who can consent = **Admins and users**; Admin consent display name/description e.g. "Access 3iCore Backend as the signed-in user"; State = Enabled.
- [ ] Scope **`access_as_user`** added the same way.

The middleware accepts a token if it contains **any** of the configured required scopes (`user_impersonation;access_as_user` by default) **or any non-empty `roles` claim**. Tokens with audience `api://<clientId>` (or the bare client ID) are accepted.

The registration also requests the delegated permission **`User.Read`** on Microsoft Graph, matching `infra/permissions.json`. In the portal: **API permissions → Add a permission → Microsoft Graph → Delegated permissions → User.Read**. `User.Read` does not require admin consent. Do not add application permissions to this registration — they belong to the managed identity (§5.3).

### 5.3 Grant app-only SharePoint/Graph roles to the managed identity

The backend calls SharePoint Online and Microsoft Graph with the Function App's **system-assigned managed identity**, so that identity's service principal needs these application app roles:

| Resource app | Application app roles | Used for |
| --- | --- | --- |
| SharePoint Online — `00000003-0000-0ff1-ce00-000000000000` | `Sites.FullControl.All`, `TermStore.ReadWrite.All`, `User.Read.All` | Site, list, file and taxonomy access through PnP; term store; SharePoint user profiles |
| Microsoft Graph — `00000003-0000-0000-c000-000000000000` | `Files.Read.All`, `Group.ReadWrite.All`, `Mail.Send`, `Sites.FullControl.All`, `Sites.ReadWrite.All`, `Tasks.ReadWrite.All`, `User.Read.All` | Files, groups/teams, mail, sites, Planner tasks and user profiles for app-only calls |

The permission set is declared in [`infra/permissions.json`](../infra/permissions.json), which `infra/grant-backend-permissions.ps1` and `infra/setup-entra-app.ps1` read by default (override with `-PermissionsFile <path>`). Application permissions in that file go to the managed identity; delegated permissions go to the app registration (§5.2).

Prerequisite: the identity exists (§3.7) and has its Azure RBAC roles (§4). Assigning an Entra app role to a managed identity **cannot be done in the Entra portal** — the managed identity has no *API permissions* page — so the supported path is the script (or the equivalent Graph PowerShell shown below):

```powershell
# -PrincipalId is printed by infra/deploy.ps1
pwsh ./infra/grant-backend-permissions.ps1 -PrincipalId <principalId>

# or resolve the principal ID from the Function App:
pwsh ./infra/grant-backend-permissions.ps1 `
  -FunctionAppName func-3icore-<customer>-prod `
  -ResourceGroupName rg-3icore-<customer>-prod
```

- [ ] `Sites.FullControl.All`, `TermStore.ReadWrite.All` and `User.Read.All` assigned to the managed identity on the SharePoint Online resource app.
- [ ] `Files.Read.All`, `Group.ReadWrite.All`, `Mail.Send`, `Sites.FullControl.All`, `Sites.ReadWrite.All`, `Tasks.ReadWrite.All` and `User.Read.All` assigned to the managed identity on the Microsoft Graph resource app.

Three details matter:
- **Consent is per resource app.** The backend talks to two SharePoint hosts (the site host and `<tenant>-admin.sharepoint.com`), but both audiences come from the same SharePoint Online resource app — one `Sites.FullControl.All` assignment covers both. `TermStore.ReadWrite.All` is an app role on that same SharePoint resource principal.
- The script is **idempotent** (it checks `Get-MgServicePrincipalAppRoleAssignment` first) and looks role GUIDs up dynamically from each resource service principal, because they differ between APIs/tenants.
- Every requested role is checked before any assignment; missing roles are collected across both resources and reported together, and the script fails instead of silently skipping them.

Manual alternative (same operations, Graph PowerShell):

```powershell
Connect-MgGraph -Scopes 'AppRoleAssignment.ReadWrite.All', 'Directory.Read.All'

$mi      = Get-MgServicePrincipal -ServicePrincipalId '<principalId>'
$spoSp   = Get-MgServicePrincipal -Filter "appId eq '00000003-0000-0ff1-ce00-000000000000'"
$graphSp = Get-MgServicePrincipal -Filter "appId eq '00000003-0000-0000-c000-000000000000'"

foreach ($value in 'Sites.FullControl.All', 'TermStore.ReadWrite.All', 'User.Read.All') {
  $role = $spoSp.AppRoles | Where-Object { $_.Value -eq $value -and $_.AllowedMemberTypes -contains 'Application' }
  New-MgServicePrincipalAppRoleAssignment -ServicePrincipalId $mi.Id -PrincipalId $mi.Id `
    -ResourceId $spoSp.Id -AppRoleId $role.Id
}

foreach ($value in 'Files.Read.All', 'Group.ReadWrite.All', 'Mail.Send', 'Sites.FullControl.All',
                 'Sites.ReadWrite.All', 'Tasks.ReadWrite.All', 'User.Read.All') {
  $role = $graphSp.AppRoles | Where-Object { $_.Value -eq $value -and $_.AllowedMemberTypes -contains 'Application' }
  New-MgServicePrincipalAppRoleAssignment -ServicePrincipalId $mi.Id -PrincipalId $mi.Id `
    -ResourceId $graphSp.Id -AppRoleId $role.Id
}
```

These assignments require **Cloud Application Administrator**, **Global Administrator** or **Privileged Role Administrator** in the customer tenant. Like Azure RBAC, they can take a few minutes to propagate.

### 5.4 Approve the SPFx API access request

After the SPFx package is deployed to the tenant app catalog and a user opens the web part, approve the pending request (tenant admin, SharePoint admin center):

- [ ] SPFx package `webApiPermissionRequests` contains `{ "resource": "3iCore Backend - <customer>", "scope": "user_impersonation" }` — the `resource` string must match the app registration display name exactly.
- [ ] Go to **SharePoint admin center (`https://<tenant>-admin.sharepoint.com`) → Advanced → API access → Pending requests**.
- [ ] Select the request for **3iCore Backend - <customer>** (and the **Microsoft Graph** requests the web part needs) → **Approve**.
- [ ] Confirm the requests move from *Pending* to *Approved* (propagation can take several minutes; re-open the page if the SPFx call still returns `403 insufficient_scope`).

If the app registration's display name ever changes, the SPFx `webApiPermissionRequests.resource` value must change with it and the approval must be repeated.

Optional, only if `GET v1/secrets` is used: create Key Vault secrets `AZ-FN-KEY` and `AZ-Search-API-KEY` with the values that endpoint should return. In keyless mode the app never needs them (see Known caveats). No certificate secret is needed unless the certificate fallback is enabled (§6).

---

## 6. Step-by-step: Function App configuration (app settings)

Portal: **Function App → Settings → Environment variables → App settings** (older portal: **Configuration → Application settings**). Use **Advanced edit** to paste all rows at once, then **Apply → Save** (the app restarts).

| # | App setting name | Value for this customer | Secret? | Notes |
| --- | --- | --- | --- | --- |
| 1 | `AzureWebJobsStorage__accountName` | `st3icore<customer>prod` | No | Host-level keyless connection. Required for queue/timer triggers when no connection string is set. Add `AzureWebJobsStorage__clientId` + `AzureWebJobsStorage__credential=managedidentity` **only** for a user-assigned identity. |
| 2 | `StorageAccountName` | `st3icore<customer>prod` | No | App table/queue clients (`https://{name}.table.core.windows.net`, `https://{name}.queue.core.windows.net`) |
| 3 | `SearchUrl` | `https://srch-3icore-<customer>-prod.search.windows.net` | No | No trailing slash required; scheme `https` only |
| 4 | `KVVaultUri` | `https://kv-3icore-<customer>-prod.vault.azure.net/` | No | Keep the trailing slash. Read by `GET v1/secrets` and by the certificate fallback. |
| 5 | `AdminUrl` | `https://<tenant>-admin.sharepoint.com` | No | SharePoint admin site; used by `v1/org/languages` and the org re-index timer |
| 6 | `TermStoreId` | `<term store ID>` | No | **Optional.** Leave unset to use the default site collection term store |
| 7 | `IndexMode` | `SearchIndex` | No | Do not use `TableIndex` — this deployment provisions the search indexes |
| 8 | `AzureAd__TenantId` | `<customer tenant ID>` | No | Enables HTTP bearer validation |
| 9 | `AzureAd__ClientId` | `<clientId>` | No | The frontend API registration — the API the SPFx app calls |
| 10 | `AzureAd__RequiredScopes` | `user_impersonation;access_as_user` | No | **Optional**; this is the default when unset |
| 11 | `APPLICATIONINSIGHTS_CONNECTION_STRING` | `InstrumentationKey=...` | Sensitive (contains ingestion key) | From App Insights → Overview → Connection string |
| — | `FUNCTIONS_WORKER_RUNTIME` | `dotnet-isolated` | No | Set automatically at creation — leave as is |
| — | `FUNCTIONS_EXTENSION_VERSION` | `~4` | No | Set automatically at creation — leave as is |
| — | `AzureAd__Audience` | *(not set)* | — | Leave unset: the default accepted audiences are `<clientId>` and `api://<clientId>` |
| — | `AADAppId` | *(not set)* | — | **Certificate fallback only — leave unset for managed identity.** Client ID of the app registration that owns the certificate |
| — | `TenantId` | *(not set)* | — | **Certificate fallback only — leave unset for managed identity.** Tenant of that app registration |
| — | `VaultCertName` | *(not set)* | — | **Certificate fallback only — leave unset for managed identity.** Key Vault secret holding the base64 PFX |
| — | `Thumbprint` | *(not set)* | — | **Certificate fallback only (local development) — leave unset for managed identity.** Certificate thumbprint in `Cert:\CurrentUser\My`; ignored in Release builds |

**Managed identity (default):** set rows 1–11 only. The backend picks managed identity whenever the certificate configuration is incomplete — that is the default and the recommended deployment.

**Certificate fallback (special cases only):** set `AADAppId`, `TenantId` and `VaultCertName` (or `Thumbprint`) **all together** to switch the backend to the certificate flow. `BackendAuthMode.cs` holds the exact rule, and the PFX secret must be password-free (`CertificateProvider.GetFromKeyVaultAsync` loads it with a null password).

**Do NOT set these:**

- `AzureWebJobsStorage` (connection string) — the portal usually creates it. **Delete it.** If a connection string is present it *wins* over `StorageAccountName` and the app silently drops back to key-based auth; the host-level `__accountName` setting then has no effect on the worker clients. (Portal-created `AzureWebJobsStorage__blobServiceUri` / `__queueServiceUri` / `__tableServiceUri` are identity-based and may stay.)
- `SearchKey` — leave unset. Its presence switches search clients to key-based auth; the identity path is what §4 provisions. If you must use a key temporarily, it has to be an **admin** key for index management and `v1/search/setup/verify`.

```bash
az functionapp config appsettings set -g rg-3icore-<customer>-prod -n func-3icore-<customer>-prod --settings \
  AzureWebJobsStorage__accountName=st3icore<customer>prod \
  StorageAccountName=st3icore<customer>prod \
  SearchUrl=https://srch-3icore-<customer>-prod.search.windows.net \
  KVVaultUri=https://kv-3icore-<customer>-prod.vault.azure.net/ \
  AdminUrl=https://<tenant>-admin.sharepoint.com \
  IndexMode=SearchIndex \
  AzureAd__TenantId=<tenantId> \
  AzureAd__ClientId=<clientId> \
  APPLICATIONINSIGHTS_CONNECTION_STRING="<connection-string>"
```

- [ ] Rows 1–11 set (rows 6 and 10 optional).
- [ ] `AzureWebJobsStorage` connection string deleted; `SearchKey` absent.
- [ ] Certificate-fallback settings absent (`AADAppId`, `TenantId`, `VaultCertName`, `Thumbprint`) — unless the fallback is intentionally enabled.
- [ ] App restarted after saving.

**CORS** (required for the browser-based SPFx frontend): **Function App → API → CORS** → add the customer's SharePoint origins, e.g. `https://<tenant>.sharepoint.com` (and any custom domain the frontend is served from). Do not leave `*` in production.

```bash
az functionapp cors add -g rg-3icore-<customer>-prod -n func-3icore-<customer>-prod --allowed-origins https://<tenant>.sharepoint.com
```

**Optional hardening — Key Vault references.** Any sensitive value can be stored in Key Vault and referenced from an app setting:

```text
@Microsoft.KeyVault(SecretUri=https://kv-3icore-<customer>-prod.vault.azure.net/secrets/<secret-name>/)
```

The Function App identity already has **Key Vault Secrets User** (§4), which is all the reference resolution needs. Only `APPLICATIONINSIGHTS_CONNECTION_STRING` is genuinely worth moving; the rest of the table is non-secret by design.

---

## 7. Step-by-step: Publish the code

> **CRITICAL — publish in Release configuration.** The three timer functions (`T_SyncDocSites`, `T_ReIndexOrgSites`, `T_KeepWarm`) are inside `#if Release` in `3iCore_BE/Functions/Timers/Timers.cs`. A Debug build (the default for `dotnet build`, and what the repo's CI workflow produces) contains **no timer functions**. Publish with `-c Release` / Release configuration and verify §7.4.

Always publish the **whole application**, never individual functions.

### 7.1 Option A — Visual Studio

- [ ] Build → Configuration Manager → set the solution configuration to **Release**.
- [ ] Right-click `3iCore_BE` (project `TriCore`) → **Publish** → Azure → Azure Function App (Flex Consumption / Premium) → select `func-3icore-<customer>-prod` → Finish → **Publish**.
- [ ] Confirm the publish profile's Configuration is **Release** (the publish summary shows it).

### 7.2 Option B — CLI (explicit Release publish + zip deploy)

```bash
dotnet publish 3iCore_BE/TriCore.csproj -c Release -o ./publish
(cd ./publish && zip -r ../publish.zip .)          # macOS/Linux/Git Bash; the zip root must contain host.json
az functionapp deployment source config-zip -g rg-3icore-<customer>-prod \
  -n func-3icore-<customer>-prod --src ./publish.zip
```

PowerShell for the zip step: `Compress-Archive -Path ./publish/* -DestinationPath ./publish.zip -Force`.

Core Tools alternative (run from the repository root; confirm the CLI's default configuration is Release by checking §7.4 afterwards):

```bash
func azure functionapp publish func-3icore-<customer>-prod --dotnet-isolated
```

Notes:
- `az functionapp deployment source config-zip` is the deterministic path because *you* control the build configuration. If your CLI exposes `az functionapp deploy --src`, that is the newer equivalent.
- On Flex Consumption the deployment package lands in a container in `st3icore<customer>prod`, and the host keeps its state there — which is why **Storage Blob Data Contributor** for the app identity (§4) is assigned before the first publish.

### 7.3 Option C — CI (recommended for repeat customer deployments)

Use one GitHub Actions workflow with a matrix or one parameterized workflow per customer, authenticating with **OIDC federated credentials** (no stored secrets):

- [ ] Create a dedicated *deployment* app registration (once, in the partner tenant or per customer tenant) and add a **Federated credential**: issuer `https://token.actions.githubusercontent.com`, subject `repo:<org>/<repo>:environment:<customer>` (or `:ref:refs/heads/main`).
- [ ] Grant that identity **Contributor** on `rg-3icore-<customer>-prod` (and **Website Contributor** if you scope tighter).
- [ ] Workflow: `permissions: id-token: write`, then `azure/login@v1` with `client-id` / `tenant-id` / `subscription-id`, then `dotnet publish -c Release`, then `azure/functions-action@v1` (`app-name: func-3icore-<customer>-prod`, `package: ./publish`, `scm-do-build-during-deployment: false`, `sku: flexconsumption`).
- [ ] Keep one environment per customer so the federated subject and the deployment approvals are separated per customer.

The repo's existing `.github/workflows/ci.yml` only builds and tests (Debug); it does not deploy.

### 7.4 After publish

- [ ] **Function App → Functions** lists **38 functions**: 30 HTTP (`GetSitePages`, `GetFoldersAndFiles`, `GetOrgLanguages`, `RefreshContentIndex`, `IndexContent`, `DeleteIndexContent`, `ExtractContentInfo`, `ExtractAndIndexContent`, `RefreshFilesIndex`, `IndexFile`, `AddDocSite`, `GetAllDocSites`, `DeleteDocSite`, `IndexAllFiles`, `RefreshOrgIndex`, `ClearOrgIndex`, `IndexPolicies`, `RefreshPoliciesIndex`, `VerifySearchSetup`, `GetSecrets`, `DeleteLink`, `GetMyLinks`, `AddLink`, `GetCollections`, `SecureFunction`, `CreateCollection`, `UpdateCollection`, `DeleteCollection`, `UpdateLink`, `MoveLinkToCollection`), **5 queue** (`Q_ProcessDocSite`, `Q_ProcessDocSiteLibrary`, `Q_ProcessDocLibraryChanges`, `Q_ProcessDocFiles`, `Q_IndexOrgItem`), **3 timer** (`T_SyncDocSites`, `T_ReIndexOrgSites`, `T_KeepWarm`).

If the three `T_*` functions are missing, the deployment was built in Debug: redo the publish in Release. Nothing else about a Debug build reveals the problem until a scheduled job silently never runs.

---

## 8. Step-by-step: Initialize the search indexes

The refresh endpoints are **destructive**: each deletes and recreates its index (all documents are lost). Call them only at initial setup or when a schema rebuild is intended. All HTTP endpoints require a bearer token (§6 must be complete).

1. `POST /api/v1/files/index/refresh` — creates `ix-3icore-files` (fields, suggester `sg`, synonym map `3icore-synonyms`).
2. `POST /api/v1/content/index/refresh` — creates `ix-3icore-content` (fields, semantic config `Content semantic`, synonym map).
3. `POST /api/v1/org/index/refresh` — creates `ix-3icore-org`.
4. `GET /api/v1/search/setup/verify` — read-only check; must return `"allPassed": true`.

- [ ] `ix-3icore-files` created.
- [ ] `ix-3icore-content` created (semantic config `Content semantic` present).
- [ ] `ix-3icore-org` created.
- [ ] `v1/search/setup/verify` returns `allPassed: true`.

```bash
BASE=https://func-3icore-<customer>-prod.azurewebsites.net/api
TOKEN=$(az account get-access-token --resource "api://<clientId>" --query accessToken -o tsv)

curl -i -X POST "$BASE/v1/files/index/refresh"   -H "Authorization: Bearer $TOKEN"
curl -i -X POST "$BASE/v1/content/index/refresh" -H "Authorization: Bearer $TOKEN"
curl -i -X POST "$BASE/v1/org/index/refresh"     -H "Authorization: Bearer $TOKEN"
curl -s  "$BASE/v1/search/setup/verify"          -H "Authorization: Bearer $TOKEN"
```

PowerShell:

```powershell
$base  = "https://func-3icore-<customer>-prod.azurewebsites.net/api"
$token = az account get-access-token --resource "api://<clientId>" --query accessToken -o tsv
$h = @{ Authorization = "Bearer $token" }
Invoke-RestMethod -Method Post -Uri "$base/v1/files/index/refresh"   -Headers $h
Invoke-RestMethod -Method Post -Uri "$base/v1/content/index/refresh" -Headers $h
Invoke-RestMethod -Method Post -Uri "$base/v1/org/index/refresh"     -Headers $h
Invoke-RestMethod -Method Get  -Uri "$base/v1/search/setup/verify"   -Headers $h | ConvertTo-Json -Depth 5
```

If the call returns `401`, the token is missing/expired or has the wrong audience. If it returns `403 insufficient_scope`, the token carries none of `user_impersonation` / `access_as_user` and no `roles` claim — a delegated user token from a client that has consented to the API scope (i.e. the SPFx app) or an app-only token with an app role is required. For repeatable automation, add an **app role** to the app registration (App roles → Create app role, Allowed member types = Applications, e.g. value `Backend.Verify`), grant it to the automation identity, and request `scope=api://<clientId>/.default`; the resulting `roles` claim is accepted without any scope.

`ix-3icore-policies` is **not** created by any endpoint (see Known caveats). Until it exists, `POST`/`PATCH`/`DELETE v1/policies` fail with a search error.

---

## 9. Verification checklist

- [ ] **Host starts clean.** Function App → **Log stream** (or Application Insights → Logs) shows no `WARNING: Missing critical configuration settings` and no `WARNING: Microsoft Entra ID authentication is DISABLED`. Expected (informational) line: `WARNING: Using keyless authentication (DefaultAzureCredential) for: Azure AI Search, Table/Queue storage` — this confirms no keys are in use.
- [ ] **Search contract passes.** `GET /api/v1/search/setup/verify` → `"allPassed": true` with `index.ix-3icore-files/org/content exists` checks green and `synonymMap.exists` green (a `403` there means the identity lacks **Search Service Contributor**, or a non-admin `SearchKey` is configured).
- [ ] **An HTTP call returns 200 with a token.** `GET /api/v1/sharepoint/pages?url=https://<tenant>.sharepoint.com/sites/<site>` → `200` and a JSON array (`data: "page"` entries). This exercises Entra validation, the managed identity, PnP and SharePoint in one call.
- [ ] **Queue pipeline is live.** `PUT /api/v1/files/sites` with `{ "siteUrl": "https://<tenant>.sharepoint.com/sites/<site>", "libraryName": "Documents" }` → `200`; then `POST /api/v1/files/index/all` → `200`; then **Storage account → Queues → `process-docsite`** shows messages (and they drain as `Q_ProcessDocSite` consumes them). *Note:* `AddDocSite` only registers the site (`needsUpdate = true`); it does not enqueue by itself — `v1/files/index/all` or `T_SyncDocSites` does.
- [ ] **Timers exist and ran.** Functions list shows `T_SyncDocSites`, `T_ReIndexOrgSites`, `T_KeepWarm`; Application Insights shows an invocation of `T_SyncDocSites` at host start (`RunOnStartup = true`). `T_ReIndexOrgSites` (Saturday 04:30) and `T_SyncDocSites` (Sunday 01:00) will run on schedule; `T_KeepWarm` every 10 minutes is the quickest proof that the host is warm.
- [ ] **Telemetry is flowing.** Application Insights → **Transaction search** shows requests for the calls made above; **Live metrics** shows the app. If nothing appears, `APPLICATIONINSIGHTS_CONNECTION_STRING` is missing or points at the wrong resource.
- [ ] **Frontend can call the API.** From the deployed SPFx web part (or Postman with the SPFx client's token), a request to any `v1/...` route succeeds; a `403` means the API access approval in §5.4 is still pending.
- [ ] **Secrets are not in settings.** App settings contain no `AzureWebJobsStorage` connection string and no `SearchKey`.

---

## 10. Per-customer deployment checklist (copy-paste template)

```text
Customer: ____________________   Tenant: ____________________
Subscription: ________________   Region: ____________________
Tenant ID: ____________________  Client ID: __________________
Function App: __________________  Storage: __________________
Search: _______________________  Key Vault: ________________
Managed identity principal ID: _____________________________
```

- [ ] 1. Resource group `rg-3icore-<customer>-prod` created
- [ ] 2. Storage account `st3icore<customer>prod` created (Standard LRS, no anonymous blob access)
- [ ] 3. AI Search `srch-3icore-<customer>-prod` created, **Basic** or higher (Free has no semantic ranker)
- [ ] 4. Key Vault `kv-3icore-<customer>-prod` created, **RBAC permission model**
- [ ] 5. Application Insights `appi-3icore-<customer>-prod` created, connection string copied
- [ ] 6. Function App `func-3icore-<customer>-prod` created (.NET 10 isolated, Flex Consumption or Premium)
- [ ] 7. System-assigned managed identity enabled, principal ID recorded
- [ ] 8. 7 tables + 5 queues created in the storage account
- [ ] 9. RBAC: Search → Search Index Data Contributor + Search Service Contributor
- [ ] 10. RBAC: Storage → Storage Table + Queue + Blob Data Contributor
- [ ] 11. RBAC: Key Vault → Key Vault Secrets User
- [ ] 12. Frontend API app registration `3iCore Backend - <customer>` created (single tenant); client ID recorded
- [ ] 13. Application ID URI `api://<clientId>`, scopes `user_impersonation` and `access_as_user` added
- [ ] 14. App-only roles assigned to the managed identity from `infra/permissions.json`: SharePoint `Sites.FullControl.All`, `TermStore.ReadWrite.All`, `User.Read.All`; Graph `Files.Read.All`, `Group.ReadWrite.All`, `Mail.Send`, `Sites.FullControl.All`, `Sites.ReadWrite.All`, `Tasks.ReadWrite.All`, `User.Read.All` (`infra/grant-backend-permissions.ps1`)
- [ ] 15. App settings 1–11 set (`AzureWebJobsStorage__accountName`, `StorageAccountName`, `SearchUrl`, `KVVaultUri`, `AdminUrl`, `IndexMode`, `AzureAd__TenantId`, `AzureAd__ClientId`, `APPLICATIONINSIGHTS_CONNECTION_STRING`)
- [ ] 16. `AzureWebJobsStorage` connection string and `SearchKey` deleted; certificate-fallback settings absent
- [ ] 17. CORS allows `https://<tenant>.sharepoint.com`
- [ ] 18. Code published in **Release** configuration; 38 functions listed including all 3 `T_*`
- [ ] 19. `POST v1/files/index/refresh`, `v1/content/index/refresh`, `v1/org/index/refresh` called
- [ ] 20. `GET v1/search/setup/verify` → `allPassed: true`
- [ ] 21. `GET v1/sharepoint/pages?url=...` → `200` with a token
- [ ] 22. `AddDocSite` + `v1/files/index/all` → messages appear in `process-docsite`
- [ ] 23. SPFx API access request approved in SharePoint admin center → Advanced → API access
- [ ] 24. Application Insights shows requests and traces (no missing-settings warning in Log stream)
- [ ] 25. `ix-3icore-policies` created manually (§12, caveat 4) — or the customer accepts that the policies API is non-functional

---

## 11. Rollback / teardown

Per-customer teardown is complete and safe — nothing is shared with other customers.

- [ ] **Delete the resource group** — removes the Function App, storage account (host + data), AI Search, Key Vault, Application Insights and the Log Analytics workspace if it was created for this customer:

```bash
az group delete -n rg-3icore-<customer>-prod --yes --no-wait
```

- [ ] **Delete the app registration** (removes the frontend API registration and its exposed scope):

```bash
az ad app delete --id <clientId>
```

- [ ] The managed identity's app-role assignments (SharePoint/Graph) are removed with the Function App identity when the resource group is deleted — no separate cleanup.
- [ ] **Remove the SPFx API permission grant** in **SharePoint admin center → Advanced → API access → Approved requests**, for `3iCore Backend - <customer>` (and any Microsoft Graph request added only for this product). If the frontend is retired, also remove the SPFx package from the tenant app catalog.
- [ ] **Key Vault name reuse**: with a soft-delete-only vault the name is reserved for the retention period; purge it if the name must be reused immediately (only possible when purge protection is disabled):

```bash
az keyvault purge -n kv-3icore-<customer>-prod
```

- [ ] If purge protection was enabled, the vault name is unavailable until the retention period ends — record that in the customer's offboarding notes.
- [ ] Delete the local deployment artifacts (`publish/`, `publish.zip`, and any `3icore-spo.pfx` / `3icore-spo.cer` if the certificate fallback was used) from the deployment machine; a certificate private key must not be retained after handover.

---

## 12. Known caveats

1. **Timers exist only in Release builds.** `#if Release` in `3iCore_BE/Functions/Timers/Timers.cs` removes all three `T_*` functions from Debug builds. Always publish Release and verify the functions list (§7.4). This includes CI: the repo's `ci.yml` runs `dotnet build` without `-c Release`, so CI artifacts contain no timers.
2. **`T_SyncDocSites` has `RunOnStartup = true`.** It runs at **every host start**, not once after deployment, and enqueues every non-hub doc site to `process-docsite`. On a scale-to-zero plan (Flex Consumption) expect queue traffic after idle periods. It does not filter on `needsUpdate`; the pipeline then uses delta/change queries because `reIndex` has been cleared, so this is not a full re-index — but it is not free either.
3. **`GET v1/secrets` exposes secrets to any authenticated caller.** It returns Key Vault secrets `AZ-FN-KEY` and `AZ-Search-API-KEY` to anyone holding a token that satisfies the scope/role check. In the keyless deployment these secrets are not needed by the application; either do not create them, or remove/restrict the endpoint before production rollout.
4. **`ix-3icore-policies` is not created by any endpoint.** `POST v1/policies/index/refresh` only creates the table `ts3icorepolicies` (the search-index rebuild is commented out), and `SearchIndexService.RefreshPoliciesIndex(...)` exists but has no trigger. Until the index is created manually (Search portal → Indexes → New index, mirroring the `PoliciesModel` field schema: key `ListId`, searchable `ListName`, `Site`, `Policies`) or `RefreshPoliciesIndex` is invoked by a temporary code path, `POST`/`PATCH`/`DELETE v1/policies` will fail.
5. **`AddDocSite` does not enqueue indexing.** It upserts the doc site with `needsUpdate = true` and `reIndex = true`; the `process-docsite` message is produced only by `POST v1/files/index/all` or by `T_SyncDocSites`. A newly added site is not indexed until one of those runs.
6. **Key Vault references and RBAC.** `@Microsoft.KeyVault(...)` resolves with **Key Vault Secrets User** — no access policy is needed, but the vault must use the RBAC permission model (§3.4). A vault with access policies will reject the managed identity.
7. **Managed-identity app roles are script-only.** The Entra portal has no *API permissions* page for a managed identity, so the SharePoint and Graph application app roles listed in `infra/permissions.json` must be assigned with `infra/grant-backend-permissions.ps1` (or the Graph PowerShell in §5.3). If this step is skipped, the app host still starts cleanly but the affected SharePoint/Graph calls return 401/403.
8. **`GET v1/search/setup/verify` reports missing indexes as failures.** Run the three refresh calls (§8) *before* the verify call, or the `index.*.exists` checks fail even though the app is healthy. `VerifySearchSetup` never creates anything.
9. **`SearchKey` overrides keyless search auth.** If a `SearchKey` is added later for troubleshooting, it takes precedence over the managed identity and must be an **admin** key, or index refresh and the synonym-map check start failing with `403`.
10. **Certificate fallback requires a password-free PFX.** Only if certificate mode is enabled (`AADAppId` + `TenantId` + `VaultCertName`/`Thumbprint`): `CertificateProvider.GetFromKeyVaultAsync` constructs `X509Certificate2` with a `null` password, so a password-protected PFX fails at runtime. The default managed-identity deployment has no certificate to upload or rotate.
