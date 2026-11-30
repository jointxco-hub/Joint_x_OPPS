# Shared staging migration recovery baseline — 2026-11-30

Status: provenance indexed; not a clean-restore certification or deployment authorization.

## Sources
Staging only (tijiamrfnxrbitafiflj). The read-only recovery index `staging_migration_recovery_index_2026-11-30.json` records every version, statement count, length, SHA-256 of UTF-8 PostgreSQL `to_jsonb(statements)::text`, and repository candidate Git blob IDs from eight ref trees. No SQL bodies, credentials, actor identifiers, or business records were published.

- 229 staging versions; 228 have recorded SQL; 35/35 BRANDS versions have statements.
- 26 exact joined-ledger blob matches (with or without one trailing LF); 41 version matches without byte equivalence; 161 ledger-SQL-only; one missing SQL.
- Missing: 20260903090000 shared_shipping_s1. Search earlier snapshots, repository history and shipping schema/function definitions; do not substitute a no-op migration or infer original SQL from current schema.
- Git blob match does not prove replay succeeds; version/name equality is not equivalent SQL. The ledger reflects historical statements, not necessarily the current catalog after subsequent alterations.

## Export on Trinity (private, local, encrypted backup)
Use a trusted PostgreSQL client with an existing secure connection to staging; do not paste connection strings or SQL contents into chat or commit unreviewed SQL. Confirm the project endpoint separately before connecting. In an interactive psql session (not server-side COPY):
```sql
begin read only;
select count(*),count(*) filter(where cardinality(statements)>0) from supabase_migrations.schema_migrations;
\copy (select version,name,statements,encode(sha256(convert_to(to_jsonb(statements)::text,'UTF8')),'hex') as statements_sha256 from supabase_migrations.schema_migrations order by version) to 'staging_migration_ledger_private_20261130.csv' with (format csv,header true)
rollback;
```
Run from a private folder, not a repo. Preserve the CSV array field as data; do not execute it. Encrypt and checksum it using the established backup workflow. The output may contain historical secrets or environment-specific values. Inspect securely before any publication. A ledger export is NOT a database backup.

## Reconciliation and restore gates
1. Export authoritative ledger and current schema from staging into the private recovery folder. Verify count, SHA-256 fingerprints and backup checksum; preserve untouched originals.
2. Resolve missing shared_shipping_s1 and review all 41 version conflicts against recorded statements; distinguish formatting, divergent SQL and subsequent repairs.
3. Recover 161 ledger-only bodies into a private review archive by original version. Review dependencies, seed data, environment-specific config, secrets and data migrations; do not add blindly to supabase/migrations. Do not alter historical ledger rows.
4. Restore a fresh staging backup into a disposable isolated database; validate schema, auth/storage boundaries, canonical payment and invoice history and legacy Café/OPPS workflows. Restore proof is still pending.
5. Establish one shared migration source of truth and controlled version mapping across repositories. Only after schema/ledger equivalence and restore testing, consider a narrowly scoped security correction and disabled-by-default manufacturing migrations. No unrestricted db push, migration repair, production deployment or pilot enablement in this phase.

Reference: https://supabase.com/docs/guides/deployment/database-migrations
