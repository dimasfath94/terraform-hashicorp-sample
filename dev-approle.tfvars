vault_address         = "https://127.0.0.1:8200"
vault_skip_tls_verify = true

ldap_backends = {
  openldap_main = {
    path     = "ldap"
    url      = "ldap://my-openldap-server:389"
    binddn   = "cn=admin,dc=example,dc=org"
    userdn   = "ou=Hashicorp,dc=example,dc=org"
    userattr = "uid"
    schema   = "openldap"
  }
}

ldap_static_roles = {
  app_ldap_role = {
    backend_key     = "openldap_main"
    role_name       = "app-ldap-role"
    username        = "svc-database"
    rotation_period = 2764800
  }
}

kv_mounts = {
  app_config = {
    path        = "secret"
    description = "Application configuration secrets engine."
  }
}

policies = {
  read_ldap_svc_db = {
    name   = "read-ldap-svc-database"
    policy = <<-EOT
      path "ldap/static-cred/app-ldap-role" {
        capabilities = ["read"]
      }
    EOT
  }
}

enable_approle = true

approle_roles = {
  app_svc_hello = {
    role_name      = "app-svc-hello"
    token_policies = ["read-ldap-svc-database"]
    token_ttl      = 3600
    token_max_ttl  = 14400
  }
}
