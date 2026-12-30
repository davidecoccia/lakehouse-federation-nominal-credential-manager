#!/usr/bin/env bash
# Create or delete a user's placeholder secret in Key Vault.
#
# Never reads a secret value: it only lists names, sets a random placeholder, recovers, disables old versions and
# deletes. Terraform therefore never fetches a real password (not into state, not into debug logs).
# Requires the Azure CLI logged in as the platform SP (Key Vault Secrets Officer on the vault).
#
# Usage: placeholder.sh create|delete   (env: VAULT_NAME, SECRET_NAME; create also needs OWNER, SOURCE)
set -euo pipefail

: "${VAULT_NAME:?}" "${SECRET_NAME:?}"

exists() {
  [ -n "$(az keyvault secret list --vault-name "$VAULT_NAME" --query "[?name=='$SECRET_NAME'].name" -o tsv)" ]
}

soft_deleted() {
  [ -n "$(az keyvault secret list-deleted --vault-name "$VAULT_NAME" --query "[?name=='$SECRET_NAME'].name" -o tsv)" ]
}

create() {
  : "${OWNER:?}" "${SOURCE:?}"
  if exists; then
    # Never overwrite: the secret may already hold the user's real password (e.g. state was lost).
    echo "secret $SECRET_NAME already exists in $VAULT_NAME: left untouched"
    return
  fi
  if soft_deleted; then
    # Re-onboarding: recover, then disable every restored version (one may hold an old real password).
    az keyvault secret recover --vault-name "$VAULT_NAME" --name "$SECRET_NAME" -o none
    for _ in $(seq 1 60); do exists && break; sleep 5; done
    exists || { echo "recovery of $SECRET_NAME did not complete" >&2; exit 1; }
    for id in $(az keyvault secret list-versions --vault-name "$VAULT_NAME" --name "$SECRET_NAME" \
      --query "[?attributes.enabled].id" -o tsv); do
      az keyvault secret set-attributes --id "$id" --enabled false -o none
    done
  fi
  local value
  value="$(head -c 48 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 48)"
  az keyvault secret set --vault-name "$VAULT_NAME" --name "$SECRET_NAME" --value "$value" \
    --content-type password \
    --tags "owner=$OWNER" "source=$SOURCE" "status=placeholder" "managed-by=nominal-credential-manager" -o none
  echo "placeholder $SECRET_NAME created in $VAULT_NAME"
}

delete() {
  if exists; then
    az keyvault secret delete --vault-name "$VAULT_NAME" --name "$SECRET_NAME" -o none
    echo "secret $SECRET_NAME deleted from $VAULT_NAME (soft delete per vault policy)"
  fi
}

case "${1:-}" in
  create) create ;;
  delete) delete ;;
  *) echo "usage: $0 create|delete" >&2; exit 2 ;;
esac
