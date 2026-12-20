to remove existing ldap configuration:
```bash
terraform state rm vault_ldap_secret_backend.config vault_ldap_secret_backend_static_role.role 2>/dev/null || true
```


to apply:
```bash
terraform apply
```
or:
```bash
terraform plan -var-file="dev.tfvars"
```
then
```bash
terraform apply -auto-approve -var-file="dev.tfvars"
```


sample steps:
```bash
export VAULT_ADDR='https://127.0.0.1:8200'
```
```bash
export VAULT_SKIP_VERIFY='true'
```
```bash
export VAULT_TOKEN="YOUR_TOKEN"
```
```bash
export TF_VAR_ldap_default_bindpass='admin'
```

Start LDAP
```bash
docker start my-openldap-server
```

add user

```bash
docker exec -i my-openldap-server ldapadd -x -H ldap://localhost -D "cn=admin,dc=example,dc=org" -w admin -f /dev/stdin < ~/vault/user-only.ldif
```


cd terraform/


terraform apply

```bash
docker exec -it my-openldap-server ldapsearch -x -H ldap://localhost:389 -D "uid=svc-database,ou=users,dc=example,dc=org" -w "RETRIEVE NEW PASS" -b "uid=svc-database,ou=users,dc=example,dc=org" "(objectClass=*)"
```


sample for login ldap command:
```bash
docker exec my-openldap-server ldapwhoami -x -H ldap://localhost   -D "uid=svc-database,ou=Hashicorp,dc=example,dc=org"   -w "PASSWORD_SVC_DATABASE"
```

GET SECRET AND ROLE FROM VAULT UI
```bash
vault read -field=role_id auth/approle/role/app-svc-hello/role-id
```
```bash
vault write -f -field=secret_id auth/approle/role/app-svc-hello/secret-id
```

GET SECRET AND ROLE FROM CURL
```bash
curl -k --header "X-Vault-Token: YOUR_TOKEN" https://127.0.0.1:8200/v1/auth/approle/role/app-svc-hello/role-id
```
```bash
curl -k --request POST --header "X-Vault-Token: YOUR_TOKEN" https://127.0.0.1:8200/v1/auth/approle/role/app-svc-hello/secret-id
```

LOGIN FROM ROLE ID AND SECRET ID
```bash
curl -k --request POST --header "Content-Type: application/json" --data "{\"role_id\":\"YOUR_ROLE_ID\",\"secret_id\":\"YOUR_SECRET_ID\"}" https://127.0.0.1:8200/v1/auth/approle/login
```

LOGIN FROM ROLE ID AND SECRET ID WITH NAMESPACE
```bash
curl -k --request POST --header "Content-Type: application/json" --header "X-Vault-Namespace: YOUR_NAMESPACE" --data "{\"role_id\":\"YOUR_ROLE_ID\",\"secret_id\":\"YOUR_SECRET_ID\"}" https://127.0.0.1:8200/v1/auth/approle/login
```


GET SECRET AND ROLE WITH NAMESPACE FROM CURL
```bash
curl -k --header "X-Vault-Token: YOUR_TOKEN" --header "X-Vault-Namespace: YOUR_NAMESPACE" https://127.0.0.1:8200/v1/auth/approle/role/app-svc-hello/role-id
```
```bash
curl -k --request POST --header "X-Vault-Token: YOUR_TOKEN" --header "X-Vault-Namespace: YOUR_NAMESPACE" https://127.0.0.1:8200/v1/auth/approle/role/app-svc-hello/secret-id
```

get from api
```bash
curl -s --header "X-Vault-Token: YOUR_TOKEN" https://127.0.0.1:8200/v1/ldap/static-cred/app-ldap-role --insecure
```

HOW TO ADD ENV VARIBLES WINDOWS POWERSHELL
--By System
```bash
[Environment]::SetEnvironmentVariable("VAULT_ADDR", "https://127.0.0.1:8200", "Machine")
[Environment]::SetEnvironmentVariable("VAULT_ROLE_ID", "YOUR_ROLE_ID", "Machine")
[Environment]::SetEnvironmentVariable("VAULT_SECRET_ID", "YOUR_SECRET_ID", "Machine")
```

--By User
```bash
[Environment]::SetEnvironmentVariable("VAULT_ADDR", "https://127.0.0.1:8200", "User")
[Environment]::SetEnvironmentVariable("VAULT_ROLE_ID", "YOUR_ROLE_ID", "User")
[Environment]::SetEnvironmentVariable("VAULT_SECRET_ID", "YOUR_SECRET_ID", "User")
```

-- Opsional (khusus Vault Enterprise / HCP Vault):
```bash
# [Environment]::SetEnvironmentVariable("VAULT_NAMESPACE", "YOUR_NAMESPACE", "Machine")
```


HOW TO RUN sync-vault-iis.ps1
```bash
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\Scripts\sync-vault-iis.ps1" -TargetAppPools "DefaultAppPool"
```
HOW TO RUN sync-vault-winservice.ps1
```bash
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\Scripts\sync-vault-winservice.ps1" -TargetServices "VaultSyncTestSvc"
```

SAMPLE RUN BOTH 
```bash
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\Scripts\sync-vault-winservice.ps1" -TargetServices "VaultSyncTestSvc,HelloWorldSvcTest"; powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\Scripts\sync-vault-iis.ps1" -TargetAppPools "DefaultAppPool,ApiAppPool"
```

SYNC DB:

$env:db_pass = "YOUR_SA_DB_PASSWORD"

Get Password from Vault:
$jsonOutput = & curl.exe -s -k --header "X-Vault-Token: YOUR_VAULT_TOKEN" "https://127.0.0.1:8200/v1/ldap/static-cred/app-ldap-role"

($jsonOutput | ConvertFrom-Json).data.password 

RUN SCRIPT:
.\sync-credential.ps1 


