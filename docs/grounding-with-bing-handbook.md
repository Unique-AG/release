# Grounding with Bing for web search on the legacy CMT stack - handbook

This handbook explains, step by step, how to switch the **web search** tool of Unique AI from Google to
**Grounding with Bing** on a customer-managed tenant (CMT) that runs the helmfile/terraform release  
structure. It is written for the person who runs Terraform and helmfile against your Azure subscription and  
AKS cluster. You do not need to know Azure AI Foundry or Bing beforehand: every command you need is in here,  
together with what you should see.

It complements the release bundle you receive from Unique (`helmfiles/`, `terraform-modules/`, `docs/`): the
bundle contains the configuration, this document contains the order, the manual steps and the checks.

- Everything that is a **manual step on your side** (not "take over the config and plan/apply/deploy") is
  marked with **[manual]**.
- Placeholders are written in angle brackets, for example `<tenant-alias>`. Replace them with your values.
- Google web search is **not removed**. It stays available as a second option. Grounding with Bing becomes the
  default for new web search configurations.

_Recommendation: The changes cause no downtime and add an additional search provider without removing the existing (and until end of year still working) Google search provider. In the end all your environments need this change, otherwise Web Search for Unique AI will break in January 2027 - So while ideally you would perform these changes first on a non-production environment, your PROD environment needs this switch the most. So if you need to prioritize and cannot do all of them, start with PROD and do the other environments afterwards._

**Important: The existing Space configs are not switched to Bing automatically - these need to be switched manually by going into the Space configurations and changing the web-search config from Google to Bing. This needs coordination with a Space Admin on your production environment after the changes in here have been performed.**

Expected effort: about 1-2 hours including checks. There is **no downtime**: only the `assistants-core`  
deployment restarts (rolling).

---

## 1. What changes

Today the web search tool in `assistants-core` calls the Google Custom Search API. With Grounding with Bing,
`assistants-core` instead sends the search question to an **agent in an Azure AI Foundry project** in your
subscription. The agent searches Bing, reads the results and returns an answer with source links. Unique AI
then uses these results the same way it used the Google results.

```mermaid
flowchart LR
  subgraph aks [AKS - namespace chat]
    nodeChat[node-chat]
    assistantsCore[assistants-core]
  end
  subgraph az [Your Azure subscription]
    pe[Private endpoint in subnet CognitiveServices]
    foundry["AI Foundry account fdry-...-001 (project + model deployment)"]
    bing["Bing Grounding resource bgs-...-001"]
    kv[Key Vault ...-chat]
  end
  bingApi[Bing search]

  nodeChat --> assistantsCore
  assistantsCore -- "HTTPS, workload identity (Entra ID)" --> pe --> foundry
  foundry -- "project connection holds the Bing key" --> bing --> bingApi
  kv -. "3 values read by helmfile at deploy time" .-> assistantsCore
```

What Terraform creates (all in the main resource group, e.g. `uq-<project>-<stage>-main`):

| Resource                                                      | Name                                 | Purpose                                                                                                                                                                                      |
| ------------------------------------------------------------- | ------------------------------------ | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| AI Foundry account (kind `AIServices`)                        | `fdry-<full_name>-001`               | Hosts the project and the model. Public network access is **disabled**, API keys are **disabled** (Entra ID only).                                                                           |
| Private endpoint                                              | `fdry-<full_name>-001-pe`            | Makes the Foundry account reachable from AKS over your VNet (subnet `CognitiveServices`, DNS zone `privatelink.cognitiveservices.azure.com`, the same zone the speech service already uses). |
| Foundry project                                               | `<full_name>-agents-001`             | Where `assistants-core` creates and runs the Bing agent.                                                                                                                                     |
| Model deployment                                              | `gpt-4o-2024-11-20` (default)        | The model the Bing agent runs on. `DataZoneStandard` keeps model processing inside the EU data zone.                                                                                         |
| Bing Grounding resource (`Microsoft.Bing/accounts`, SKU `G1`) | `bgs-<full_name>-001`                | The Bing subscription. Location is always `global`.                                                                                                                                          |
| Project connection                                            | `<full_name>-agents-001-bsc`         | Stores the Bing key inside the Foundry project. The key never leaves Azure.                                                                                                                  |
| 3 Key Vault secrets in the chat Key Vault                     | see [4.5](#45-note-the-secret-names) | Project endpoint, connection ID, model deployment name. These are **not** credentials.                                                                                                       |
| Diagnostic setting                                            | `fdry-<full_name>-001-diag`          | Sends the Foundry audit logs to the cluster Log Analytics workspace.                                                                                                                         |

`<full_name>` is your landing zone name prefix, for example `uq-camastral-sb`. It is the same prefix your chat
Key Vault (`<full_name>-chat`) and AKS cluster already use.

**No new role assignment is needed.** The `assistants-core` workload identity already holds
`Cognitive Services User` on the main resource group, and the Foundry account is created in that resource group.

---

## 2. Prerequisites checklist

Tick every item before you start. Each item has the command to check it.

### 2.1 Release bundle

- [ ] You have the release bundle that contains this handbook (`docs/grounding-with-bing-handbook.md`). The
  ```
  Terraform and helmfile changes described below are part of that bundle.
  ```

### 2.2 Tooling and access

- [ ] Azure CLI, logged in to the right tenant and subscription:

  ```bash
  az login
  az account set --subscription <subscription-id>
  az account show -o table    # check: the Name/Id is your PROD subscription
  ```

- [ ] Terraform (same version you use today for this landing zone) and access to the Terraform state.
- [ ] `helmfile`, `helm` and `kubectl` with access to the AKS cluster (same way you deploy releases today).
- [ ] The identity that runs Terraform has the same rights it used to create the speech service (create
  ```
  Cognitive Services accounts and private endpoints in the main resource group, join the
  `CognitiveServices` subnet, write records into the `privatelink.cognitiveservices.azure.com` private DNS
  zone, write secrets into the chat Key Vault). If you created the speech service with Terraform, you are fine.
  ```
- [ ] The machine that runs `terraform init` can download from `github.com/unique-ag/terraform-modules` (the
  ```
  `speech_service` module is already loaded from there, so this normally works already).
  ```

### 2.3 Azure resource providers [manual]

Two resource providers must be registered in the subscription. Check:

```bash
az provider show --namespace Microsoft.Bing --query registrationState -o tsv
az provider show --namespace Microsoft.CognitiveServices --query registrationState -o tsv
```

Both must print `Registered`. If one prints `NotRegistered`, register it and wait until it shows `Registered`
(a few minutes):

```bash
az provider register --namespace Microsoft.Bing
az provider register --namespace Microsoft.CognitiveServices
```

### 2.4 Model quota [manual]

The model deployment needs free quota for **gpt-4o, DataZoneStandard, 250 units** (1 unit = 1000 tokens per
minute) in the region of your existing OpenAI account (Terraform variable `location_openai`, usually
`swedencentral`). Check the free quota:

```bash
az cognitiveservices usage list --location <location_openai> \
  --query "[?name.value=='OpenAI.DataZoneStandard.gpt-4o'].{name:name.value, used:currentValue, limit:limit}" -o table
```

Example output:

```text
Name                            Used    Limit
------------------------------  ------  -------
OpenAI.DataZoneStandard.gpt-4o  5001.0  30000.0
```

`Limit` minus `Used` must be at least 250 (here: 24999 free). `Used` already includes gpt-4o DataZoneStandard
deployments you may already have, because the quota is shared per subscription and region. If the command
prints nothing, the model is not offered in that region for your subscription: contact Unique.
If it is lower, either request more quota in the Azure portal (Azure AI Foundry > Quotas), or use a smaller
capacity or another model (see [4.3](#43-enable-it-in-your-tfvars)).

### 2.5 Azure Policy [manual]

If your subscription has Azure Policies that restrict resource types, locations or require customer-managed
keys, make sure these are allowed (or exempted) before you start:

- resource type `Microsoft.Bing/accounts` in location `global`
- resource type `Microsoft.CognitiveServices/accounts` (kind `AIServices`) and its child
  `Microsoft.CognitiveServices/accounts/projects` in `<location_openai>`

If a policy blocks something, `terraform apply` fails with `RequestDisallowedByPolicy` and names the policy.
Nothing is half-broken in that case: fix the policy and run the apply again.

---

## 3. Rollout overview

| Step | What                                                                                                           | Where                  | Duration            |
| ---- | -------------------------------------------------------------------------------------------------------------- | ---------------------- | ------------------- |
| 1    | Terraform: take over the changes, enable Grounding with Bing, plan and apply                                   | landing zone Terraform | 20-40 min           |
| 2    | Helm: take over the chat helmfile changes and add 3 secret references + the engine order to your tenant values | helmfiles              | 15 min              |
| 3    | Verify (pod config, DNS, a real web search)                                                                    | cluster + Unique UI    | 15 min              |
| 4    | Switch existing spaces from Google to Bing (optional, per space)                                               | Unique UI              | a few min per space |

The order matters: Terraform first (it creates the Key Vault secrets), then helmfile (it reads those secrets
at deploy time and fails if they do not exist yet).

---

## 4. Step 1 - Terraform

### 4.1 Take over the changed files

Compare the files in the bundle's `terraform-modules/` folder with your own landing zone and take over these
changes. If you have not changed these files yourself, you can copy them; otherwise merge the blocks below.

**a)** `backend.tf` - add the `azapi` provider to `required_providers` (next to `azurerm`, `azuread`, ...):

```hcl
    azapi = {
      # Grounding with Bing: Foundry project, Bing account and project connection have no azurerm resource.
      source  = "azure/azapi"
      version = "~> 2"
    }
```

**b)** `provider.tf` - add the provider configuration below the existing `provider "azurerm"` block:

```hcl
provider "azapi" {
  subscription_id = var.subscription_id
  tenant_id       = var.tenant_id
}
```

**c)** `variables.tf` - add the new variable `grounding_with_bing` (copy it from the bundle's
`terraform-modules/variables.tf`). By default it is disabled.

**d) Your root module (the file that corresponds to** `example_chat.tf` **in the bundle)** - add the
`module "bing_grounded_search"` block and the `output "grounding_with_bing_secret_names"` block from
`example_chat.tf`. They are placed right after `module "speech_service"`. Do not change anything in the block:
it only uses names that already exist in your root module (`module.context`, `module.vnet`, `module.cluster`,
`module.chat`, `local.locations.openai`).

**e)** `jumpbox` **module** - replace your `jumpbox` module folder with the bundle's `terraform-modules/jumpbox`
folder. It now contains the virtual machine module it uses in the subfolder `modules/virtual-machine`, and
`jumpbox/main.tf` points to it (`source = "./modules/virtual-machine"`, no `version` line).

Why: the jumpbox used the public module `Azure/virtual-machine/azurerm` version 2.0.0. Microsoft has removed that module from the Terraform registry, so `terraform init` fails with `Module "virtual-machine" ... cannot be found in the module registry` on any machine that does not have it cached yet. The copy in the bundle is the same version 2.0.0 (only some documentation links were shortened), so your jumpbox does **not** change: the plan shows no change for `module.jumpbox`.

### 4.2 Check the private DNS zone name

The Foundry private endpoint registers its DNS record in the private DNS zone that was created for the speech
service. That zone must be `privatelink.cognitiveservices.azure.com`. Check that your tfvars do **not**
override it with something else:

```bash
grep -n "speech_service_private_dns_zone_name" *.tfvars
```

No output (default is used) or the value `privatelink.cognitiveservices.azure.com` is correct. Any other value:
stop and contact Unique.

### 4.3 Enable it in your tfvars

Add this to your `*.auto.tfvars` file (the one that contains `kata_node_pool`, `location_openai`, ...):

```hcl
grounding_with_bing = {
  enabled = true
}
```

That uses the defaults: Foundry account in `location_openai`, model `gpt-4o` version `2024-11-20`,
`DataZoneStandard`, capacity `250`. This is a new deployment in the new Foundry account; your existing gpt-4o
deployments (if any) are not used or changed. Only if your quota check in [2.4](#24-model-quota-manual) failed, override
the deployment, for example:

```hcl
grounding_with_bing = {
  enabled = true
  deployment = {
    sku_capacity = 100
  }
}
```

### 4.4 Init, plan, apply

Run from your landing zone Terraform folder, with the same backend configuration you always use:

```bash
terraform init          # installs the new azapi provider and downloads the bing module
terraform plan -target=module.bing_grounded_search -out bing.tfplan
```

In the `terraform init` output you should see the line
`- jumpbox.virtual-machine in modules/jumpbox/modules/virtual-machine` (the local copy from 4.1 e) and at the end
`Terraform has been successfully initialized!`.

`-target=module.bing_grounded_search` limits the plan to the new Grounding with Bing resources. Without it,
Terraform would also try to undo any change that was made to your environment outside Terraform (for example an
identity added by hand in the Azure portal), and those changes have nothing to do with this rollout. Always use
the `-target` option for this rollout, also when you re-run the plan.

Terraform prints `Warning: Resource targeting is in effect` (twice) and possibly `Warning: Argument is deprecated`.
Both are expected and can be ignored.

**Read the plan before you apply.** You must see exactly these new resources, all under
`module.bing_grounded_search[0]`, and nothing to change or destroy:

```text
  + azurerm_cognitive_account.foundry_account
  + azurerm_monitor_diagnostic_setting.foundry_account[0]
  + azurerm_private_endpoint.foundry_account_private_endpoint[0]
  + azapi_resource.foundry_project["<full_name>-agents-001"]
  + azurerm_cognitive_deployment.agent_deployment
  + azapi_resource.bing_grounding
  + azapi_resource_action.bing_search_keys
  + azapi_resource.bing_search_connection["<full_name>-agents-001"]
  + azurerm_key_vault_secret.project_endpoint["<full_name>-agents-001"]
  + azurerm_key_vault_secret.bing_connection_string["<full_name>-agents-001"]
  + azurerm_key_vault_secret.bing_agent_model

Plan: 11 to add, 0 to change, 0 to destroy.
```

**If the plan shows anything else (a resource outside** `module.bing_grounded_search[0]`**, a change, a destroy or
a replace): stop, do not apply, and contact Unique.**

When the plan looks right:

```bash
terraform apply bing.tfplan
```

This takes about 10 minutes. Creating the Foundry account alone takes around 7 minutes, with
`Still creating...` messages in between; that is normal.

**The first apply often ends with one or two errors, this is expected.** Terraform creates the project, the
model deployment and the private endpoint in parallel, but Azure accepts only one operation at a time on the new
Foundry account. You then see errors like these at the end of the output:

```text
Error: Failed to create/update resource
  with module.bing_grounded_search[0].azapi_resource.foundry_project["<full_name>-agents-001"],
  ...
RESPONSE 409: 409 Conflict
ERROR CODE: RequestConflict
  "message": "Another operation is in progress on the resource ...

Error: creating Private Endpoint ... AccountProvisioningStateInvalid ... in state Accepted
```

Nothing is broken. Wait 2 minutes, then plan and apply again with the same commands:

```bash
terraform plan -target=module.bing_grounded_search -out bing.tfplan
terraform apply bing.tfplan
```

The second plan lists only the resources that are still missing (typically 4: the project, the Bing
connection, the connection string secret and the private endpoint), with `0 to change, 0 to destroy`. The second
apply takes about 2 minutes and ends with `Apply complete! Resources: 4 added, 0 changed, 0 destroyed.` If it
fails with the same errors again, repeat once more.

Note: the Bing key is read once and stored inside the Foundry project connection, so it is also in the Terraform
state. Your state is already treated as sensitive (it contains other keys too); nothing changes there.

If the apply fails, see [8.1](#81-terraform-errors). The apply can safely be run again after fixing the cause.

### 4.5 Note the secret names

```bash
terraform output grounding_with_bing_secret_names
```

Example output (your prefix is different):

```text
{
  "bing_agent_model" = "azure-ai-bing-agent-model"
  "bing_connection_string" = {
    "uq-camastral-sb-agents-001" = "azure-ai-bing-resource-connection-string-uq-camastral-sb-agents-001"
  }
  "project_endpoint" = {
    "uq-camastral-sb-agents-001" = "azure-ai-project-endpoint-uq-camastral-sb-agents-001"
  }
}
```

Write down the three secret names. Double-check that they exist in the chat Key Vault (the vault named
`<full_name>-chat`, the same vault that holds `wid-client-id-assistants-core`):

```bash
az keyvault secret list --vault-name <full_name>-chat --query "[?starts_with(name,'azure-ai-')].name" -o tsv
```

You must see the three names from the output above.

---

## 5. Step 2 - Helm

### 5.1 Take over the helmfile changes

Take over these changes from the bundle (compare with your copy, as for every release):

- `helmfiles/examples/chat.yaml`, release `assistants-core`: it now renders `ACTIVE_SEARCH_ENGINES` and, when
  the Bing secrets are set in your tenant values, the three `AZURE_AI_*` secrets plus
  `DEFAULT_AZURE_IDENTITY_CREDENTIAL_TYPE=workload` and `UNIQUE_PRIVATE_ENDPOINT_TRANSPORT_ENABLED=true`.
- `helmfiles/defaults/10_document_chat.defaults.yaml`: new default `ACTIVE_SEARCH_ENGINES: '["google"]'`
  under `chat.assistantsCore.env` (that is the current behaviour; your tenant values override it in the next step).

### 5.2 Edit your tenant values file

Open your tenant values file (the file that corresponds to `helmfiles/examples/your-tenant-alias.yaml` in the
bundle, named after your tenant alias) and find the `chat:` > `assistantsCore:` block. Make two changes.

**a) Under** `env:`**, add the engine order.** The **first** engine in the list is the default for new web search
configurations, so `bing` goes first. Keep `google` in the list so that Google stays selectable and spaces
that are configured with Google keep working:

```yaml
assistantsCore:
  env:
    SIX_API_ACTIVATED_COMPANIES: "..." # existing line, leave as is
    ACTIVE_SEARCH_ENGINES: '["bing", "google"]'
```

**b) Under** `envSecrets:`**, add the three Key Vault references.** Use the **same vault name** as in your existing
`WORKLOAD_IDENTITY_CLIENT_ID` line (the `<full_name>-chat` vault) and the three secret names from
[4.5](#45-note-the-secret-names):

```yaml
envSecrets:
  # ... existing lines (AZURE_DOCUMENT_INTELLIGENCE_ENDPOINT_DEFINITIONS, WORKLOAD_IDENTITY_CLIENT_ID,
  #     GOOGLE_SEARCH_API_KEY, SIX_API_CREDS) stay as they are ...
  AZURE_AI_PROJECT_ENDPOINT: ref+azurekeyvault://<full_name>-chat/azure-ai-project-endpoint-<full_name>-agents-001
  AZURE_AI_BING_RESOURCE_CONNECTION_STRING: ref+azurekeyvault://<full_name>-chat/azure-ai-bing-resource-connection-string-<full_name>-agents-001
  AZURE_AI_BING_AGENT_MODEL: ref+azurekeyvault://<full_name>-chat/azure-ai-bing-agent-model
```

Do **not** remove `GOOGLE_SEARCH_API_KEY`: Google stays available.

### 5.3 Diff and deploy

```bash
cd helmfiles/examples
helmfile -e <tenant-alias> -f chat.yaml -l name=assistants-core diff
```

`-l name=assistants-core` limits the diff and the deployment to the `assistants-core` service, the only service
that changes for Grounding with Bing. Without it, helmfile would also deploy every other difference between your
files and what currently runs in the cluster (for example parts of a release you have not rolled out yet). Always
use it for this rollout.

The diff must show changes for `assistants-core` only, in these three objects:

- ConfigMap `assistants-core-env`: new entries `ACTIVE_SEARCH_ENGINES: '["bing", "google"]'`,
  `DEFAULT_AZURE_IDENTITY_CREDENTIAL_TYPE: workload` and `UNIQUE_PRIVATE_ENDPOINT_TRANSPORT_ENABLED: "true"`
  (if `ACTIVE_SEARCH_ENGINES` already existed, you see it change from `'["google"]'`);
- Secret `assistants-core-secrets`: three new keys `AZURE_AI_BING_AGENT_MODEL`,
  `AZURE_AI_BING_RESOURCE_CONNECTION_STRING` and `AZURE_AI_PROJECT_ENDPOINT` (helm-diff hides the values and shows
  `'++++++++ # (N bytes)'`);
- Deployment `assistants-core`: only the `checksum/...` annotations change. The other lines shown around them are
  context, not changes.

If the diff fails with an error about `azurekeyvault` / secret not found: the vault or secret name in 5.2 is
wrong (compare with 4.5), or you are not logged in with `az login`.

When the diff looks right:

```bash
helmfile -e <tenant-alias> -f chat.yaml -l name=assistants-core sync
kubectl -n chat rollout status deploy/assistants-core --timeout=10m
```

The sync ends with `UPDATED RELEASES:` listing `assistants-core`, and the last command ends with
`deployment "assistants-core" successfully rolled out`. The sync restarts the pods by itself (the changed
`checksum/...` annotations trigger it), so no manual restart is needed.

The old `assistants-core` pods can stay in `Terminating` for up to one hour after the rollout. This is normal: they
finish the chats that are still running before they shut down. The new pods already serve all new requests.

The explicit restart makes sure the pods pick up the new secret values even if the chart would not roll them
by itself.

---

## 6. Step 3 - Verification

### 6.1 The pods have the new configuration

```bash
kubectl -n chat exec deploy/assistants-core -- printenv \
  | grep -E "ACTIVE_SEARCH_ENGINES|AZURE_AI_|DEFAULT_AZURE_IDENTITY_CREDENTIAL_TYPE|UNIQUE_PRIVATE_ENDPOINT"
```

Expected (none of these values is a credential):

```text
ACTIVE_SEARCH_ENGINES=["bing", "google"]
DEFAULT_AZURE_IDENTITY_CREDENTIAL_TYPE=workload
UNIQUE_PRIVATE_ENDPOINT_TRANSPORT_ENABLED=true
AZURE_AI_PROJECT_ENDPOINT=https://fdry-<full_name>-001.cognitiveservices.azure.com/api/projects/<full_name>-agents-001
AZURE_AI_BING_RESOURCE_CONNECTION_STRING=/subscriptions/.../connections/<full_name>-agents-001-bsc
AZURE_AI_BING_AGENT_MODEL=gpt-4o-2024-11-20
```

### 6.2 The Foundry account resolves to a private IP

```bash
kubectl -n chat exec deploy/assistants-core -- python -c \
  "import socket; print(socket.gethostbyname('fdry-<full_name>-001.cognitiveservices.azure.com'))"
```

Expected: a **private** IP address from the `CognitiveServices` subnet (for example `10.x.x.x`). If you get a
public IP, the private DNS record is missing, see [8.2](#82-runtime-errors).

### 6.3 A real web search with Bing

1. Log in to Unique AI as an administrator.
2. Create a new space (or a new assistant) with the **Web Search** tool enabled and open its web search

   configuration. The search engine is now preselected as **Grounding with Bing**. Google is still in the list.

3. In that space, ask a question that needs current information, for example

   _"What were the main news about the Swiss National Bank this week?"_

4. The answer must contain web sources (links) as references.
5. Check the logs:

   ```bash
    kubectl -n chat logs -l app.kubernetes.io/name=assistants-core --since=10m --prefix | grep -i "bing"
   ```

   (`-l app.kubernetes.io/name=assistants-core` reads the logs of all `assistants-core` pods; the search runs on
   only one of them.)

   For the **very first** search you see these lines, in this order:

   The `404` line is expected and logged as `INFO`: the agent does not exist yet in the Foundry project, so it is
   created automatically on first use (this takes about 8 seconds, once). Every later search only logs
   `Searching with bing` and `Opened Bing Responses stream ...`. There must be no `403`, `401` or
   `Azure AI project endpoint is not set` errors.

When all of this works, Grounding with Bing is live.

---

## 7. Step 4 - Existing spaces

The engine order only decides the **default** engine, i.e. the one used when a web search configuration does
not name an engine yet. Spaces and assistants whose saved web search configuration already names an engine keep
it, which is Google for existing spaces. They continue to work unchanged.

To move an existing space to Bing, a space administrator opens the space's **Web Search** tool configuration,
changes the search engine to **Grounding with Bing** and saves. Do this per space, at your own pace. A good
order is: one test space first, then the most used spaces, then the rest.

Once all spaces are on Bing and you want to remove Google completely, contact Unique: this is a separate change
(removing `google` from `ACTIVE_SEARCH_ENGINES` and the Google key) and must only happen after no space uses
Google anymore.

---

## 8. Troubleshooting

### 8.1 Terraform errors

| Error during `terraform apply`                                                                                         | Cause                                                                                                                       | What to do                                                                                            |
| ---------------------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------- |
| `Module "virtual-machine" ... cannot be found in the module registry` (during `terraform init`)                        | The old `jumpbox` folder is still in use                                                                                    | Do [4.1](#41-take-over-the-changed-files) e), then run `terraform init` again.                        |
| `MissingSubscriptionRegistration` ... `Microsoft.Bing`                                                                 | Resource provider not registered                                                                                            | Do [2.3](#23-azure-resource-providers-manual), then apply again.                                      |
| `InsufficientQuota` / `quota` on `azurerm_cognitive_deployment.agent_deployment`                                       | Not enough model quota in `location_openai`                                                                                 | Request quota or lower `sku_capacity` ([4.3](#43-enable-it-in-your-tfvars)), then plan + apply again. |
| `RequestDisallowedByPolicy`                                                                                            | An Azure Policy blocks a resource                                                                                           | The error names the policy. Allow/exempt it ([2.5](#25-azure-policy-manual)), apply again.            |
| `409 Conflict` / `RequestConflict`, or `AccountProvisioningStateInvalid ... in state Accepted`, on the Foundry account | Azure was still busy with a previous step on the same account (expected on the first apply, see [4.4](#44-init-plan-apply)) | Wait 2 minutes and run the targeted plan + apply from 4.4 again.                                      |
| `CustomSubdomainNameAlreadyTaken` / name already in use                                                                | The global name `fdry-<full_name>-001` is taken                                                                             | Contact Unique.                                                                                       |
| `403` / `AuthorizationFailed` on the private endpoint or DNS zone                                                      | The Terraform identity misses a right (see [2.2](#22-tooling-and-access))                                                   | Grant the right, apply again.                                                                         |

### 8.2 Runtime errors

Look at the `assistants-core` logs while you run a web search:
`kubectl -n chat logs -l app.kubernetes.io/name=assistants-core --since=10m --prefix | grep -iE "bing|foundry|azure"`.

| Symptom                                                                                | Cause                                                                         | What to do                                                                                                                                                                                                                                                                                                                                                                                                             |
| -------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| "Grounding with Bing" is not in the search engine list                                 | Pods do not have `ACTIVE_SEARCH_ENGINES` with `bing`                          | Check [6.1](#61-the-pods-have-the-new-configuration); redo [5.2](#52-edit-your-tenant-values-file)/[5.3](#53-diff-and-deploy).                                                                                                                                                                                                                                                                                         |
| `Azure AI project endpoint is not set` or `Bing Resource Connection String is not set` | The `AZURE_AI_*` secrets are not in the pod                                   | Check [6.1](#61-the-pods-have-the-new-configuration). The `envSecrets` lines in 5.2 are missing or in the wrong place.                                                                                                                                                                                                                                                                                                 |
| `403` / `PermissionDenied` from Foundry                                                | The `assistants-core` identity has no role on the Foundry account             | Check the role (command below). It must list `Cognitive Services User` on the main resource group.                                                                                                                                                                                                                                                                                                                     |
| `403` with "public access is disabled", or a timeout / connection error                | Traffic goes to the public endpoint, or the private endpoint is not reachable | Check [6.2](#62-the-foundry-account-resolves-to-a-private-ip). Public IP: the DNS record in `privatelink.cognitiveservices.azure.com` is missing or the zone is not linked to the AKS VNet. Private IP but timeout: a network rule (NSG on the `CognitiveServices` subnet, or a network policy in the cluster) blocks port 443 from the AKS pod subnet. The speech service uses the same path, compare with its rules. |
| `DeploymentNotFound`                                                                   | `AZURE_AI_BING_AGENT_MODEL` does not match the deployment name                | Compare the value from [6.1](#61-the-pods-have-the-new-configuration) with the deployment in the Foundry account.                                                                                                                                                                                                                                                                                                      |
| `429` / rate limit                                                                     | Model capacity too small for your usage                                       | Raise `sku_capacity` ([4.3](#43-enable-it-in-your-tfvars)), plan + apply.                                                                                                                                                                                                                                                                                                                                              |

Check the role assignment of the `assistants-core` identity:

```bash
CLIENT_ID=$(az keyvault secret show --vault-name <full_name>-chat --name wid-client-id-assistants-core --query value -o tsv)
az role assignment list --assignee "$CLIENT_ID" --all -o table
```

---

## 9. Rollback

Going back to Google is a configuration change only and takes a few minutes:

1. In your tenant values, set `ACTIVE_SEARCH_ENGINES: '["google", "bing"]'` (Google first again). Leave the

   `AZURE_AI_*` secret references in place so that spaces that were already switched to Bing keep working.

2. `helmfile -e <tenant-alias> -f chat.yaml -l name=assistants-core sync`, then

   `kubectl -n chat rollout status deploy/assistants-core --timeout=10m` (the pods restart by themselves).

3. Switch spaces that you moved to Bing back to Google in their web search configuration, if needed.

Only if you want to remove the Azure resources as well: first remove `bing` from `ACTIVE_SEARCH_ENGINES` and the
three `AZURE_AI_*` lines from the tenant values and deploy (step 2 above), **then** set
`grounding_with_bing = { enabled = false }` and run
`terraform plan -target=module.bing_grounded_search -out bing.tfplan` / `terraform apply bing.tfplan` (the plan
must show `0 to add, 0 to change, 11 to destroy`, all under `module.bing_grounded_search[0]`). In the other order, helmfile fails because the Key Vault secrets it references are gone.

---

## 10. Reference

### 10.1 Terraform variable `grounding_with_bing`

| Field                                     | Default                 | Meaning                                                                                            |
| ----------------------------------------- | ----------------------- | -------------------------------------------------------------------------------------------------- |
| `enabled`                                 | `false`                 | Creates the resources from section 1.                                                              |
| `location`                                | `location_openai`       | Region of the Foundry account and the model. The private endpoint always stays in the VNet region. |
| `deployment.name`                         | `gpt-4o-2024-11-20`     | Name of the model deployment (ends up in the `azure-ai-bing-agent-model` secret).                  |
| `deployment.model_name` / `model_version` | `gpt-4o` / `2024-11-20` | Model the Bing agent runs on. Azure retires this version on 2027-04-14.                            |
| `deployment.sku_name`                     | `DataZoneStandard`      | Deployment type. `DataZoneStandard` = processing inside the EU data zone.                          |
| `deployment.sku_capacity`                 | `250`                   | Capacity in units of 1000 tokens per minute. Must fit your quota.                                  |

### 10.2 Changing the model later

Needed at the latest before the model's retirement date. Check the quota for the new model first ([2.4](#24-model-quota-manual)
with the new model name in the query), then override the deployment in your tfvars, for example:

```hcl
grounding_with_bing = {
  enabled = true
  deployment = {
    name          = "<model>-<version>"
    model_name    = "<model>"
    model_version = "<version>"
  }
}
```

Run the targeted plan from [4.4](#44-init-plan-apply). It must show exactly
`Plan: 1 to add, 1 to change, 1 to destroy.`: `azurerm_cognitive_deployment.agent_deployment` is replaced and
`azurerm_key_vault_secret.bing_agent_model` is updated. Apply it, then run the diff and sync from
[5.3](#53-diff-and-deploy) right away: the diff shows only `AZURE_AI_BING_AGENT_MODEL` changing in
`assistants-core-secrets`. Between the apply and the end of the rollout (about 3 minutes) Bing searches fail,
because the old deployment is gone. The first search afterwards creates a new agent automatically (the
`404 ... creating then retrying` log line from [6.3](#63-a-real-web-search-with-bing)).

### 10.3 Helm values (tenant file, `chat.assistantsCore`)

| Key                                                   | Value                                                                                                  |
| ----------------------------------------------------- | ------------------------------------------------------------------------------------------------------ |
| `env.ACTIVE_SEARCH_ENGINES`                           | `'["bing", "google"]'` - first entry = default engine for new configurations                           |
| `envSecrets.AZURE_AI_PROJECT_ENDPOINT`                | `ref+azurekeyvault://<full_name>-chat/azure-ai-project-endpoint-<full_name>-agents-001`                |
| `envSecrets.AZURE_AI_BING_RESOURCE_CONNECTION_STRING` | `ref+azurekeyvault://<full_name>-chat/azure-ai-bing-resource-connection-string-<full_name>-agents-001` |
| `envSecrets.AZURE_AI_BING_AGENT_MODEL`                | `ref+azurekeyvault://<full_name>-chat/azure-ai-bing-agent-model`                                       |

### 10.4 Further reading

- [Grounding with Bing Search tool (Microsoft Learn)](https://learn.microsoft.com/azure/ai-foundry/agents/how-to/tools/bing-grounding)
- [Grounding with Bing pricing](https://www.microsoft.com/en-us/bing/apis/grounding-pricing)
- Terraform module used: `azure-bing-grounded-search` [2.1.0](https://github.com/Unique-AG/terraform-modules/tree/dc3cc760393ef366179ed5179d16e3c1547f22f2/modules/azure-bing-grounded-search)
