# Infrastructure setup guide

This guide takes you from an empty Azure subscription and an Azure DevOps project to a working pipeline that deploys the Azure ML platform (`infra/main.bicep`) into a resource group.

What gets deployed (per environment): managed identity `id-energy`, Log Analytics + Application Insights, Key Vault, Container Registry, a workspace storage account, an ADLS Gen2 data lake (containers `source`, `raw`, `processed`, `inference-logs`), the Azure ML workspace `mlw-energy-<env>`, role assignments, and a `cpu-cluster` compute cluster (`Standard_DS3_v2`, 0 to 2 nodes).

Deployment is **resource-group scoped**: the resource group must exist before the pipeline runs.

## Prerequisites

- An Azure subscription where you are Owner (or Contributor + User Access Administrator).
- Permission in Entra ID to create app registrations (needed by the service connection).
- An Azure DevOps organization and project, with this repo in it (Azure Repos, or GitHub connected to the project).
- Azure CLI (`az`) installed locally and `git`.
- Hosted pipeline parallelism (see troubleshooting if you get "No hosted parallelism").

Placeholders used below: `<tenant-id>`, `<subscription-id>`, `<rg>`, `<region>`, `<sp-object-id>`.

---

## 1. Azure one-time setup

### 1.1 Sign in and select the subscription

```bash
az login --tenant <tenant-id>
az account set --subscription <subscription-id>
az account show --query "{tenant:tenantId, sub:id}" -o table
```

### 1.2 Register resource providers

An RG-scoped service connection cannot register providers, so a user with subscription rights does it once:

```bash
for p in Microsoft.MachineLearningServices Microsoft.Storage Microsoft.KeyVault \
         Microsoft.ContainerRegistry Microsoft.OperationalInsights \
         Microsoft.Insights Microsoft.ManagedIdentity; do
  az provider register --namespace $p
done
# Wait until all show Registered
az provider list --query "[?namespace=='Microsoft.MachineLearningServices' || namespace=='Microsoft.Storage' || namespace=='Microsoft.KeyVault' || namespace=='Microsoft.ContainerRegistry' || namespace=='Microsoft.OperationalInsights' || namespace=='Microsoft.Insights' || namespace=='Microsoft.ManagedIdentity'].{ns:namespace,state:registrationState}" -o table
```

### 1.3 Create the resource group

The dev RG is `arthur-rg-test` (the value of `resourceGroup:` in `pipelines/azure-pipelines-infra.yml`). Use any name, but keep the pipeline in sync.

```bash
az group create -n arthur-rg-test -l eastus
```

### 1.4 Check vCPU quota

`cpu-cluster` can scale to 2 x `Standard_DS3_v2` (4 vCPU each). Make sure the region has quota:

```bash
az vm list-usage -l eastus -o table | grep -Ei "DSv2|Total Regional"
```

If short, request a quota increase or lower `computeMaxNodes` / change `computeVmSize` in the parameter file.

### 1.5 Get your Entra object ID (for `developerObjectId`)

Storage shared-key access is disabled, so a human needs data-plane roles on the storage accounts and workspace. The Bicep grants them to the user whose object ID is in `infra/params/dev.bicepparam`.

It must be the object ID of your user **in the same tenant as the subscription**:

```bash
az login --tenant <tenant-id>
az ad signed-in-user show --query id -o tsv
```

Or in the portal: Entra ID → Users → your user → Object ID (confirm the directory shown in the top right is the subscription's tenant). An ID from another tenant fails with `PrincipalNotFound`. Set `developerObjectId = ''` to skip these assignments.

---

## 2. Azure DevOps setup

### 2.1 Create the service connection

1. Project settings → Pipelines → **Service connections** → **New service connection** → **Azure Resource Manager**.
2. Identity type: **App registration (automatic)** with **Workload identity federation** (Entra issuer; this is the default for new connections).
3. Scope level: **Resource group**; pick the subscription and `arthur-rg-test`.
4. **Service connection name: `sc-energy-dev`** (must match `serviceConnection:` in `pipelines/azure-pipelines-infra.yml` exactly).
5. Leave "Grant access permission to all pipelines" ticked, or authorize later (2.4).

If you have an older connection that uses the Azure DevOps issuer (being retired), open it → **Edit** → convert to the Entra issuer.

### 2.2 Grant the connection's identity roles on the resource group

The identity needs **two** roles on the RG: `Contributor` (deploy, what-if) and `Role Based Access Control Administrator` (the Bicep creates role assignments).

Find the service principal object ID, any of:

```bash
# from the connection's app (client) ID: Service connection → Manage App registration → Application (client) ID
az ad sp show --id <app-id> --query id -o tsv
```

- Portal: from the connection use **Manage App registration**, then open the **Enterprise application** and copy its Object ID (not the app registration's object ID).
- The object ID is also printed in `AuthorizationFailed` errors.

Assign the roles:

```bash
RG_ID=$(az group show -n arthur-rg-test --query id -o tsv)

az role assignment create --assignee-object-id <sp-object-id> \
  --assignee-principal-type ServicePrincipal --role "Contributor" --scope $RG_ID

az role assignment create --assignee-object-id <sp-object-id> \
  --assignee-principal-type ServicePrincipal --role "Role Based Access Control Administrator" --scope $RG_ID
```

Role assignments can take a few minutes to propagate.

### 2.3 Create the pipeline

1. Pipelines → **New pipeline** → select your repo.
2. Choose **Existing Azure Pipelines YAML file**.
3. Path: **`/pipelines/azure-pipelines-infra.yml`**.
4. Save (do not run yet if `main` does not exist; see section 3).

Do **not** select `pipelines/templates/deploy-infra.yml`. It is a template; doing so prompts for `serviceConnection`/`dependsOn` and fails with "The pipeline must contain at least one stage with no dependencies". To fix a wrong choice: pipeline → Edit → ⋮ → **Triggers** → YAML → **YAML file path**.

### 2.4 Authorize the service connection for the pipeline

On the first run click **Permit** when prompted, or go to the service connection → **Security** → **Pipeline permissions** → add the pipeline.

### 2.5 Environment (optional approvals)

The environment `energy-dev` is auto-created on first run (Pipelines → **Environments**). Open it → ⋮ → **Approvals and checks** to require approval before Deploy.

---

## 3. Repo configuration

### 3.1 Set `developerObjectId`

Edit `infra/params/dev.bicepparam` and set your object ID from step 1.5:

```bicep
param developerObjectId = '<your-entra-object-id>'
```

### 3.2 Check pipeline values

In `pipelines/azure-pipelines-infra.yml`, confirm:

```yaml
serviceConnection: sc-energy-dev
resourceGroup: arthur-rg-test      # your dev RG
```

### 3.3 Create `main` and make it the default branch

The Deploy stage only runs on `refs/heads/main`. Other branches run Build + What-if only (by design).

```bash
git checkout -b main
git push -u origin main
```

Then Repos → **Branches** → ⋮ on `main` → **Set as default branch**. Pushes to `main` that touch `infra/` or the pipeline files trigger the pipeline.

---

## 4. First run and verify

Run the pipeline from `main` (Pipelines → your pipeline → **Run pipeline**, leave `deployProd` unticked). Approve the **Permit** prompt if shown.

Success looks like three stages, all green:

1. **Build and lint**: installs Bicep, lints `main.bicep`, compiles both param files.
2. **Preview dev**: what-if. Expect about 18 creates and about 5 "Unsupported" entries. The unsupported ones are role assignments for the not-yet-created `id-energy` identity; this is normal.
3. **Deploy dev**: `az deployment group create`. The job log ends with outputs: `workspaceName` (`mlw-energy-dev`), `dataLakeName`, `keyVaultName`, `containerRegistryName`, `identityClientId`, `computeName` (`cpu-cluster`).

Verify:

```bash
az resource list -g arthur-rg-test -o table
az ml workspace show -n mlw-energy-dev -g arthur-rg-test --query name -o tsv   # needs: az extension add -n ml
az ml compute list -w mlw-energy-dev -g arthur-rg-test -o table
```

Re-running a failed deployment is safe (idempotent). Runs from other branches stop after Preview.

---

## 5. Troubleshooting

| Error / symptom | Cause | Fix |
|---|---|---|
| `references service connection sc-energy-dev which could not be found` | Connection name differs from `serviceConnection:` in the pipeline, or it is not authorized for the pipeline. | Rename the connection to exactly `sc-energy-dev` (or edit the YAML). Authorize it (2.4). |
| Warning/failure about the Azure DevOps issuer being retired | Connection uses the old AzDO federation issuer. | Edit the connection and convert to the Entra issuer; new connections use Entra by default. |
| `AuthorizationFailed` ... `Microsoft.Resources/deployments/whatIf/action` | Identity lacks `Contributor` on the RG. | Assign Contributor (2.2). The error prints the object ID. Wait a few minutes. |
| `AuthorizationFailed` on `Microsoft.Authorization/roleAssignments/write` | Identity lacks `Role Based Access Control Administrator` on the RG. | Assign it (2.2). |
| `MissingSubscriptionRegistration` / provider not registered | Resource providers not registered on the subscription. | Register them as a subscription-rights user (1.2). |
| `PrincipalNotFound` on 4 role assignments | `developerObjectId` is from a different tenant than the subscription. | Re-fetch with `az login --tenant <tenant-id>` then `az ad signed-in-user show --query id -o tsv`; or set `''`. |
| `The pipeline must contain at least one stage with no dependencies` (prompts for serviceConnection/dependsOn) | Pipeline created from `templates/deploy-infra.yml`. | Point the pipeline at `/pipelines/azure-pipelines-infra.yml` (2.3). |
| Deploy stage skipped | Run was not on `refs/heads/main`. | Run/merge on `main` (3.3). |
| Pipeline does not trigger | No `main` branch, or change did not touch `infra/` / pipeline files. | Create `main` (3.3); touch a path in the trigger list or run manually. |
| `No hosted parallelism has been purchased or granted` | New org has no free hosted agent grant. | Request the free grant (https://aka.ms/azpipelines-parallelism-request) or use a self-hosted agent (change `pool:`). |
| Compute cluster fails with quota error | Not enough regional vCPU for `Standard_DS3_v2`. | Check `az vm list-usage -l <region>`; request quota or reduce `computeMaxNodes`/change `computeVmSize`. |
| Redeploy after teardown fails on Key Vault or workspace name | Soft-deleted resources still hold the name. | See teardown below. |

### Teardown notes

- **Key Vault** is soft-deleted. In dev purge protection is off, so: `az keyvault purge -n <kv-name>` (find with `az keyvault list-deleted`). Prod has purge protection on and cannot be purged before retention (7 days) ends.
- **AML workspace** is soft-deleted: `az ml workspace delete -n mlw-energy-dev -g arthur-rg-test --permanently-delete`, or purge it from the portal afterwards. To remove everything else, delete the RG: `az group delete -n arthur-rg-test --yes`.

---

## 6. Adding prod

1. Create the prod RG: `az group create -n rg-energy-prod -l <region>`.
2. Create a second service connection named **`sc-energy-prod`** (same method as 2.1, scoped to `rg-energy-prod`) and give its identity Contributor + Role Based Access Control Administrator on that RG (2.2).
3. Optionally set `developerObjectId` in `infra/params/prod.bicepparam` (it is currently omitted, so no developer role assignments).
4. Run the pipeline from `main` and tick **Deploy to prod after dev** (`deployProd`). Prod runs only after Deploy dev succeeds; the `energy-prod` environment is auto-created, and you should add approvals there.
