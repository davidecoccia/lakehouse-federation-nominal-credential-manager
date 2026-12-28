# Operations

## Onboarding a user

1. Add the person to the users group in Entra (it reaches Databricks through the identity sync).
2. Add `username: db_username` under each source they need in `config/user_mapping.yaml`.
3. Apply `stacks/users`. The user gets, per source, a placeholder secret, a connection and a catalog.
4. Tell the user to open the Credential App (`app_url` platform output) and set their password.

## Password change (end users)

1. Change the password **on the source database first**, the usual way.
2. Open the Credential App, enter the same password twice, save.
3. The connection uses the new value on its next credential refresh. No Terraform run is needed.

Users receive an email 30 days before the password stored in Key Vault expires, and again at expiry.

## Offboarding

Remove the user from the group or from the mapping and apply `stacks/users`. Grants, catalog, connection and
secret are deleted. The secret stays recoverable according to the vault's soft-delete policy; if the same user is
onboarded again, the soft-deleted secret is recovered, all restored versions are disabled, and a new placeholder
version is added, so the user must set their password again.

## DB username change

Change the value in `config/user_mapping.yaml` and apply. The connection is updated in place; the secret is
untouched, so the user must set the password of the new account in the app.

## Writer SP secret rotation

The writer SP client secret rotates every 180 days on the next `stacks/platform` apply after the rotation date.
Redeploy the app afterwards (deployment step 3) so it picks up the new secret.

## Reports after each users-stack apply

- `unmapped_users`: in the group but with no mapping in any source.
- `mapped_but_not_in_group`: in the mapping (`source/username`) but not in the group.

## Audit

- Key Vault `AuditEvent` logs go to Log Analytics (and Sentinel). They show the writer SP as the caller of every
  `SecretSet`; the Credential App logs one JSON line per write with the user, source and secret name (never the
  value) in the app logs.
- Unity Catalog secret access is in `system.access.audit`:

      SELECT event_time, user_identity.email, action_name, request_params
      FROM system.access.audit
      WHERE action_name LIKE '%Secret%'
      ORDER BY event_time DESC
