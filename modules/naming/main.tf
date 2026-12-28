terraform {
  required_version = ">= 1.11"
}

variable "usernames" {
  description = "Databricks usernames (any case). Output is keyed by the value exactly as passed in."
  type        = list(string)
}

locals {
  normalized = { for u in var.usernames : u => lower(trimspace(u)) }
  digest     = { for u, n in local.normalized : u => sha256(n) }
  slug_raw = {
    for u, n in local.normalized :
    u => trim(substr(trim(replace(split("@", n)[0], "/[^a-z0-9]+/", "_"), "_"), 0, 30), "_")
  }
}

output "names" {
  value = {
    for u in var.usernames : u => {
      secret_name = "u-${substr(local.digest[u], 0, 40)}"
      user_slug   = local.slug_raw[u] == "" ? "user" : local.slug_raw[u]
      hash6       = substr(local.digest[u], 0, 6)
    }
  }
}
