# OPPS-106 RC6-O — staging release evidence and production gates
Date: 2026-12-02 (SAST)
Status: sandbox end-to-end accepted; production **HOLD**; live QR issuance disabled.
Base commit: e1a69bcd0c120753d03548f29bddee4ec5b7a6dc (remote feature/106-cafe-visibility-qr).
This evidence branch does not replace or merge the feature branches.

## Exact installed staging SQL (archive only)
The .sql.txt files under installed-staging/ are exact single statements from the hosted staging migration ledger, including all transactional guards. Each was read back from GitHub and checked against the original UTF-8 byte count and SHA-256 using PostgreSQL. These are NOT deployable production migrations. Do not rename into supabase/migrations, execute against production, run an unrestricted db push, or repair migration history to match this archive.

| Version | Name | Bytes | SHA-256 |
|---|---|---:|---|
| 20261202072115 | brands_rc1o_release1_security_inventory_integrity | 108356 | 01cb5a455cd5c2d96b4d0b13c4d729115fa0e21ba2ad94eb8f5e408f4312a93d |
| 20261202101903 | opps106_rc6j_payment_foundation_disabled | 97680 | 400913811ccf0cf4e2fbda1f2e9ecfe4684d30362f9d498f1c6ca8394af66cd5 |
| 20261202113527 | opps106_rc6m2_callback_jwt_role_compatibility | 4571 | d416decbbbb9a546f13f27a8352f4146f1fdd495fb1099b8d63e0cc69de15134 |

The Brands migration is a recorded dependency/baseline, not permission to deploy Brands. RC6-M2 changes exactly two old JWT role expressions to auth.role(), preserving function ownership, ACLs, search_path and all other logic. Staging ledger: 232 rows, latest 20261202113527.

## Acceptance evidence
- Isolated rollback rehearsal: 178 data-table fingerprints, 13 Brands definitions, existing views and nine baseline payment definitions preserved. Historical replay and conflict acceptance passed; two historical receipts correctly require review rather than fabricated provenance.
- Hosted staging database installation and read-only access gates passed.
- Controlled Cafe order QS-261202-27FD, R90: modern jointx_qr_v2 checkout, sandbox merchant/reference bound, provider callback initially returned 503 due to two legacy role checks. After RC6-M2, genuine resent ITN settled the request and one completed receipt.
- Normal staff handoff produced one linked paid OPPS order; Finance contains one R90 PayFast income projection, same tenant, test=true and excluded_from_reports=true.
- OPPS-INV-2026-0006: approved, then explicit staff action Sync existing invoice receipts. Paid R90, zero balance, exactly one invoice payment linked to original canonical receipt, no reconciliation issues, one Finance transaction still R90, no additional income.
- Live issue controls: 0 enabled, 0 configured live policy entries, 0 live checkout/payment requests at final read-only verification. No production database or gateway changes performed.
- This is acceptance of the sandbox workflow with staff receipt synchronization; not proof of automatic invoice approval settlement, full live gateway execution or all invoice scenarios.

## Source parity
Exact content matches between deployed staging and base commit for:
- quick-solution-qr-opps106-scan v8: 4fc8b80a898975f9b41aefb950f7860dff93afa1
- quick-solution-qr-opps106-notify v6: 4509865c2fca75367c0118ce11e3bb4667e9de62
- _shared/qrGatewayEnvironmentContract.js: 84b3b9fb0d1e6afbafa0c446a6e96230bdeb52a3
- quick-solution-qr-opps106-preflight v3: 16a1290df617e107defeb8137897bc80f520aa41

Live candidate source exists in base:
- live-scan index.ts: 5c18a71482f70844586f4ba282db07a730aa2317
- live-notify index.ts: 9bf292fe76d2d76657d7ab62aff12fd5c0ce4633
Neither listed as deployed staging Edge Function. Live scanner CORS return origin remains __LIVE_ORIGIN_DISABLED_UNTIL_REVIEW__. The current DB QR issuer hardcodes staging scanner URL. Live candidates need environment-specific routing and reviewed gateway profile, trusted ingress and merchant separation. Do not substitute production secrets or route legacy callbacks to the new endpoints without verified compatibility.

## Controlled release sequence
1. Identify production project explicitly and conduct read-only inventory: migration ledger/historical divergence, schema definitions, owners/ACLs, existing payment and receipt constraints, triggers, Brands prerequisites, Edge versions, Vercel deployments and runtime routing. Record fingerprints without revealing secrets or customer data. No production writes.
2. Review exact feature source plus migration dependency graph. Derive a separate production-targeted candidate against observed production baseline; retain existing controls disabled and do not blindly replay staging ledger. Verify issuer/return/notify routing and environment-specific merchant profile; resolve trusted source-IP ingress and ensure browser return never settles. Separate live code from legacy routes. Preserve existing tenant boundaries and reporting exclusions.
3. Back up production using a verified independent archive, schema and Edge source export; hash and rehearse restore in isolated network-none database with jobs disabled. Rehearse transactional candidate with exact rollback, unchanged pre-existing data/definitions except explicitly intended changes, and no live gateway calls. Re-run regression and negative-authority tests against production baseline.
4. Review a change manifest with user and obtain explicit production installation approval. Install only the approved disabled foundation; record exact migration history and verify data preservation, ACLs, disabled policies and legacy routes. Deploy only reviewed compatible Edge/UI builds with issuance disabled. Verify deployment versions, target project, and no accidental route or secret drift.
5. Obtain separate live activation approval after all release gates pass. Use a single dedicated authorized order, time-limited eligibility and approved live merchant policy; never allow sandbox credentials on live route. Verify one provider capture -> one canonical receipt -> OPPS -> Finance -> invoice; monitor exceptions. Disable temporary issuance immediately after canary. Broad activation is a separate decision.

## Rollback/stop criteria
Stop on any baseline/hash drift, wrong project or gateway environment, unexpected enabled issuance, authorization regression, ambiguous callback identity, duplicate receipt/Finance row, missing reporting exclusion, unverified source ingress, or unexpected migration/route changes. Before any external capture, rollback uncommitted migration transaction on failure, or use a separately reviewed reversal for committed schema changes. For deployed UI/Edge failures disable new issuance and revert only the reviewed routing/build while preserving valid callbacks and legacy paths. After a capture, do not restore an old DB over newer payment receipts or erase reconciliation evidence; block new issuance and reconcile verified provider notifications, then use an audited forward fix or reviewed compensating migration. Full restore is disaster recovery only and requires explicit approval plus reconciliation of post-backup transactions. Never fabricate a receipt, manually mark an ambiguous payment paid, or bypass authorization.

## Open items
- Production baseline and current migration-history divergence not inspected here.
- Production-targeted SQL, live routing, ingress, credentials configuration and live positive settlement not accepted.
- Exact current local working-tree state not inspected; previous short local commit b29fae4 could not be resolved through GitHub compare. This branch is pinned to the verified remote commit, not a claim that local uncommitted changes are included.
- Separate OPPS smoke test QS-261202-S26I (R300) remains unclassified in staging from prior inspection; leave untouched unless separately approved for cleanup.
- No migration files added to active supabase/migrations; no main merge, production deployment, gateway activation or new payment authorized by this archive.
