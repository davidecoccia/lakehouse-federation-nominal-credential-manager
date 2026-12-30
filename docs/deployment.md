# Deployment

Read [prerequisites.md](prerequisites.md) first.

1. **Configuration.** Copy `config/sources.example.yaml` to `config/sources.yaml` and
   `config/user_mapping.example.yaml` to `config/user_mapping.yaml`, then edit both. Both files are git-ignored.
   Never put a user or password in `sources.yaml`.
2. **Platform stack (admin).** Copy `stacks/platform/terraform.tfvars.example` to `terraform.tfvars`, fill it in,
   configure your state backend, then:

       terraform -chdir=stacks/platform init
       terraform -chdir=stacks/platform apply

   `catalog_workspace_ids` lists the approved workspaces: the one that runs the Credential App and every workspace
   where users query their catalogs. The secrets catalog and every user catalog are `ISOLATED` and bound to these
   workspaces only.

   **Upgrading a deployment whose secrets catalog is still `OPEN`:** the admin cannot change the catalog's
   isolation once the platform SP owns it, and an `ISOLATED` catalog without a binding is unreachable. As a
   metastore admin, bind it first, then set it to `ISOLATED` as the platform SP, import the binding, and apply:

       databricks workspace-bindings update-bindings catalog <secrets_catalog_name> \
         --json '{"add":[{"workspace_id":<id>,"binding_type":"BINDING_TYPE_READ_WRITE"}]}'
       databricks catalogs update <secrets_catalog_name> --isolation-mode ISOLATED   # as the platform SP
       terraform -chdir=stacks/platform import 'databricks_workspace_binding.secrets["<id>"]' \
         '<id>|catalog|<secrets_catalog_name>'

3. **Deploy the app code.** Terraform uploads the code and creates the app; deploying a version is a separate
   step. Repeat it after every change in `app/` (and after the writer secret rotates, see
   [operations.md](operations.md)):

       databricks apps deploy "$(terraform -chdir=stacks/platform output -raw app_name)" \
         --source-code-path "$(terraform -chdir=stacks/platform output -raw app_source_code_path)"

4. **Users stack (platform SP).** Copy `stacks/users/terraform.tfvars.example` to `terraform.tfvars` and fill it
   from the platform outputs (`secrets_catalog_name`, `manifest_volume_path`, `catalog_workspace_ids`). Run it **as the platform service
   principal** (`platform_sp_application_id` output), never as a person:

       export ARM_TENANT_ID=... ARM_CLIENT_ID=<platform_sp_application_id>
       export ARM_USE_OIDC=true            # in CI with a federated credential; or ARM_CLIENT_SECRET=...
       export DATABRICKS_AUTH_TYPE=azure-client-secret   # or github-oidc / azure-msi, matching the above
       az login --service-principal ...   # same SP: the placeholder script uses the Azure CLI (bash required)
       terraform -chdir=stacks/users init
       terraform -chdir=stacks/users apply

   Check the `unmapped_users` and `mapped_but_not_in_group` outputs after each apply.

5. **Schedule.** Run the users stack in CI on a schedule (for example hourly) or after each group or mapping
   change. Group membership is read from the Databricks account group, so Entra changes are picked up after the
   identity sync.
6. **Custom sender domain (recommended for production).** By default the welcome email comes from an
   Azure-managed domain (`DoNotReply@<id>.azurecomm.net`), which mail filters often treat as spam: in the
   end-to-end tests every email landed in the recipient's spam folder. Set `notifier_custom_domain` in the platform
   stack, apply, then complete the domain verification (SPF and DKIM records) in the Azure Communication Services
   portal, and ask your mail team to allow the sender.
