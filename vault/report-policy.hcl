# What the workload "report" may do in Vault. Everything else is denied.
path "database/creds/report" { capabilities = ["read"] }   # a fresh, read-only DB user
path "kv/data/demo/report"   { capabilities = ["read"] }   # one stored secret
