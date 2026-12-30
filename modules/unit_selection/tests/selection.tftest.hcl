run "selects_group_members_with_a_mapping" {
  command = plan

  variables {
    source_names    = ["pg_main", "pg_extra"]
    group_usernames = ["Alice@Contoso.com", "bob@contoso.com", "carol@contoso.com"]
    user_mapping = {
      pg_main  = { "alice@contoso.com" = "alice_db", "bob@contoso.com" = "bob_db", "dave@contoso.com" = "dave_db" }
      pg_extra = { "ALICE@contoso.com" = "alice_db" }
    }
  }

  assert {
    condition = toset(keys(output.units)) == toset([
      "pg_main/alice@contoso.com", "pg_main/bob@contoso.com", "pg_extra/alice@contoso.com",
    ])
    error_message = "Units must be exactly group members that have a mapping, per source."
  }

  assert {
    condition     = output.units["pg_main/alice@contoso.com"].object_name == "fed_pg_main_alice_7c33b2" && output.units["pg_main/alice@contoso.com"].secret_name == "u-7c33b2e6eb98134873600fcd9d4c0d202ede269f" && output.units["pg_main/alice@contoso.com"].db_username == "alice_db"
    error_message = "Unit attributes must follow the naming rules."
  }

  assert {
    condition     = output.unmapped_users == tolist(["carol@contoso.com"])
    error_message = "Group members without any mapping must be reported."
  }

  assert {
    condition     = output.mapped_but_not_in_group == tolist(["pg_main/dave@contoso.com"])
    error_message = "Mapped users outside the group must be reported."
  }
}

run "rejects_unknown_source" {
  command = plan

  variables {
    source_names    = ["pg_main"]
    group_usernames = []
    user_mapping    = { nope = { "a@contoso.com" = "a" } }
  }

  expect_failures = [var.user_mapping]
}

run "rejects_shared_database_account" {
  command = plan

  variables {
    source_names    = ["pg_main"]
    group_usernames = []
    user_mapping    = { pg_main = { "a@contoso.com" = "shared_db", "b@contoso.com" = "SHARED_DB " } }
  }

  expect_failures = [var.user_mapping]
}
