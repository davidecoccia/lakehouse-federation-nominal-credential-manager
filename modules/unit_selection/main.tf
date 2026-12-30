terraform {
  required_version = ">= 1.11"
}

variable "source_names" {
  type = list(string)
}

variable "group_usernames" {
  description = "Usernames of the users group members (any case)."
  type        = list(string)
}

variable "user_mapping" {
  description = "Per source: databricks username => DB username."
  type        = map(map(string))

  validation {
    condition     = alltrue([for s in keys(var.user_mapping) : contains(var.source_names, s)])
    error_message = "user_mapping references a source that is not defined in sources.yaml."
  }

  # Nominal access: every person needs their own database account. Compared case-insensitively, as most
  # databases treat unquoted account names.
  validation {
    condition = alltrue([
      for s, users in var.user_mapping :
      length(distinct([for db in values(users) : lower(trimspace(db))])) == length(users)
    ])
    error_message = "user_mapping maps two people to the same database account on one source. Every person needs their own account."
  }
}

variable "object_prefix" {
  type    = string
  default = "fed"
}

locals {
  group = toset([for u in var.group_usernames : lower(trimspace(u))])
  pairs = flatten([
    for s, users in var.user_mapping : [
      for u, db in users : { source = s, username = lower(trimspace(u)), db_username = db }
    ]
  ])
  mapped_usernames = distinct([for p in local.pairs : p.username])
}

module "naming" {
  source    = "../naming"
  usernames = local.mapped_usernames
}

locals {
  units = {
    for p in local.pairs : "${p.source}/${p.username}" => merge(p, {
      secret_name = module.naming.names[p.username].secret_name
      object_name = "${var.object_prefix}_${p.source}_${module.naming.names[p.username].user_slug}_${module.naming.names[p.username].hash6}"
    }) if contains(local.group, p.username)
  }
}

output "units" {
  value = local.units
}

output "unmapped_users" {
  value = sort([for u in local.group : u if !contains(local.mapped_usernames, u)])
}

output "mapped_but_not_in_group" {
  value = sort([for p in local.pairs : "${p.source}/${p.username}" if !contains(local.group, p.username)])
}
