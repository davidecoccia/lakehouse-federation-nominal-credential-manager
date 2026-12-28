output "units" { value = { for k, m in module.unit : k => m.catalog_name } }
output "unmapped_users" { value = module.selection.unmapped_users }
output "mapped_but_not_in_group" { value = module.selection.mapped_but_not_in_group }
