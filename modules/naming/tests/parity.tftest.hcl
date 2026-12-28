variables {
  usernames = [
    "mario.rossi@contoso.com",
    "Mario.Rossi@Contoso.com",
    "anna-maria.de_luca+test@contoso.com",
    "x@contoso.com",
    "___@contoso.com",
    "averyveryverylonglocalpartthatexceedsthirtychars@contoso.com",
  ]
}

run "matches_shared_vectors" {
  command = plan

  assert {
    condition     = length(output.names) == length(jsondecode(file("../../tests/vectors/secret_names.json")))
    error_message = "Every vector username must be passed to the module."
  }

  assert {
    condition = alltrue([
      for v in jsondecode(file("../../tests/vectors/secret_names.json")) :
      output.names[v.username].secret_name == v.secret_name &&
      output.names[v.username].user_slug == v.user_slug &&
      output.names[v.username].hash6 == v.hash6
    ])
    error_message = "Terraform naming diverges from tests/vectors/secret_names.json."
  }
}
