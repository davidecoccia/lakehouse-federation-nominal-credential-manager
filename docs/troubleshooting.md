# Troubleshooting

| Symptom | Likely cause | What to check |
|---|---|---|
| Users stack fails creating a connection with "secret not found" | Unity Catalog has not imported the new Key Vault secret yet, or cannot reach the vault | Re-apply after a minute; Key Vault firewall / private endpoint for serverless; service credential role assignment |
| App shows "You have no database sources assigned" for a user who has units | The identity header differs from the Databricks username | Set `identity_header` (for example `x-forwarded-preferred-username`) in the platform stack, apply, redeploy the app |
| App says "Configuration problem" | Key Vault returned 401/403 to the writer SP | Writer role assignment on the vault; role assignment propagation delay (up to a few minutes); writer secret rotated but app not redeployed |
| App says "Key Vault is not reachable" | Network path from serverless to the vault | NCC private endpoint, vault firewall |
| No welcome email after onboarding | Email in spam (Azure-managed sender domain), Logic App, ACS, sender domain or vault firewall | Recipient's spam folder: use a verified custom sender domain (deployment step 6); Logic App run history (403 on `Get_versions` = vault firewall, see prerequisites); `Communication and Email Service Owner` role for the Logic App identity; sender domain verified; Event Grid subscription healthy |
| Queries fail after a password change | DB password not changed first, or the compute still holds the old password (see [operations](operations.md#password-changes-and-running-compute)) | Change the password on the database first; restart the SQL warehouse or cluster, or use a new serverless session |
| Queries fail on a dedicated (single-user) cluster | Dedicated compute requires owning the connection | Use serverless or standard access mode compute |
| `mapped_but_not_in_group` is not empty | Users in the mapping are missing from the group (or the identity sync has not run) | Group membership in Entra and the sync to Databricks |
