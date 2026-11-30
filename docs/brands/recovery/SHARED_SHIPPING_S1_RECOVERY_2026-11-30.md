# Shared shipping S1 recovery investigation — 2026-11-30

Staging project tijiamrfnxrbitafiflj. Read-only inspection. The migration ledger records 20260903090000 shared_shipping_s1 but its statements are NULL. Current public.shipping_methods exists with RLS; public.orders and public.xlab_orders have JSONB shipping_snapshot, numeric shipping_fee, and shipping_method; public.opps_invoices has shipping_charge and courier metadata. The following current function fingerprints were inspected (not evidence of original migration equivalence):

- _xos_shipping_snapshot(uuid,uuid,numeric,text): 001ed682ca54fab78a82494ac5210b10
- get_tenant_shipping_methods(uuid): 4177f189431df6d6e07906f1d5bc8a3b
- _shipping_methods_touch(): ad080cbf7ac45f2c264c3753e15b4048
- admin_list_tenant_shipping_methods(uuid): 9d1c452093b7bfb1ad7e63074d1c1953
- admin_set_tenant_shipping_methods(uuid,jsonb): 4808df2e969ec2adc78eb4c4d7447b6f
- _shipping_staff_tenant(uuid): b0aca88d327a10f23764ebc1e590e43a

Repository tree and commit search did not return the original file. Historical work references point to X LAB local worktree C:\wt\xlab-shipping-s1, feat/shared-shipping-s1-xlab, commits a22fccc and 8b36561; OPPS feat/shared-shipping-s1-opps, ebf0d2a and 5120f3f. GitHub file reads at both branches and the four abbreviated refs returned 404. These are historical leads, not verified remote source. Locate local worktree or backups; preserve both versions and hashes. Do not infer which version applied solely from present schema or a migration ledger placeholder.

Local read-only checks (PowerShell):
```powershell
$wt = 'C:\wt\xlab-shipping-s1'
$file = 'supabase/migrations/20260903090000_shared_shipping_s1.sql'
Test-Path (Join-Path $wt $file)
git -C $wt status --short
git -C $wt log --all --oneline -- $file
git -C $wt cat-file -t 8b36561
git -C $wt cat-file -t a22fccc
if (Test-Path (Join-Path $wt $file)) {
    Get-FileHash (Join-Path $wt $file) -Algorithm SHA256
}
```

Archive distinct commits using git archive in a new private folder; do not use PowerShell redirection for original file recovery (encoding may change). Do not apply recovered SQL until independently reviewed, and do not publish historical SQL before checking secrets.

Export: scripts/recovery/export_staging_ledger.psql writes CSV only to the local client working directory from a read-only repeatable-read transaction, checks expected ledger baseline (not proof of endpoint identity), and never executes archived SQL. Run after confirming staging connection, from a NEW private non-repository directory; the export filename must not already exist. scripts/recovery/verify_staging_ledger.py validates all 229 version records and the 228 SQL hashes against docs/brands/recovery/staging_migration_recovery_index_2026-11-30.json. The export is not a full backup. Encrypt using established Trinity backup procedure. Local export and recovery have not been executed; no database change or migration repair.
