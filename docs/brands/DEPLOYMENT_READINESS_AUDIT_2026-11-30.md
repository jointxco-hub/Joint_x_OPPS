# BRANDS manufacturing deployment-readiness audit — 2026-11-30

Decision: **NO-GO for live manufacturing activation**. All 14 single-order blank lifecycle stages are rehearsed, not deployed. The latest full rollback rehearsal is commit 11e938fed63a6b499738a37c5ef4d491a7dd3a7f. No production audit or mutation was performed. Scope: feature/brands-21-merchant-management and Joint X XOS Staging (tijiamrfnxrbitafiflj).

## Evidence and release gates
| ID | Priority | Finding / evidence | Required exit criteria |
|---|---|---|---|
| SEC-01 | P0 | inventory_variant_availability_v is owned by postgres, has no reloptions, and anon SELECT grant. Staging anon role actually returned 4 rows (count only). | Separate security-only migration; security_invoker=true; revoke anon/PUBLIC grants; verify authorized staff, customer/anon, nonmember, second tenant and service use, PostgREST exposure and legacy reads. Test rollback passed for anon denied and existing admin sees expected tenant rows. |
| FIN-01 | P0 | _mirror_opps_order_row derives retail status from orders.payment_status=paid; rehearsal preserves reconciliation_required and invoice ledger, so retail mirror reports pending_payment even after internal fulfilment. Live settlement SQL is REVIEW_ONLY. | Define invoice-owned projection with provider/manual provenance, no retail checkout/payment duplication; negative tests for sandbox, disputes, refunds, stale review, and mismatch. Do not set paid/deposit fields merely to fix presentation. |
| INV-01 | P0 | Existing inventory availability view sums full active reservations; picking candidate adjusts pilot prefix only. Existing inventory_consume_reservation/release/reserve are anon executable (body guards exist); direct variant updates remain available to inventory reviewers. | Harden grants and tenant authorization; choose canonical remaining-quantity semantics; prevent unledgered changes, negative availability and competing reservations, including legacy callers; test true concurrent sessions (not sequential DO blocks), lock ordering, deadlock/retry, cross-tenant, partial picks and adjustments. |
| SNAP-01 | P0 | order_line_component_snapshots has insert/select policies but no user-defined trigger in staging; rehearsal freezes orders but does not comprehensively freeze specification inputs. | Verify existing grants/RLS and every mutation RPC; protect immutable accepted revision, invoice, configuration, mapping, component snapshots and allocation lineage. Race-test payment evidence, quote revisions, stock and release. |
| MIG-01 | P0 | Latest full rehearsal is ~239 KB, includes nested prior fixtures and temporary guards; review candidates are docs/sql, not production migrations. Rehearsal uses test flags, fixed location, phase-specific guards and manual evidence only. | Extract one coherent forward migration sequence; eliminate fixture IDs, test GUCs and test-only checks from production path only after replacing them with explicit opt-in and production-grade authority; rollback/disable strategy that preserves committed ledger records. Diff against staging and live schema before any deploy; advisors and fresh backup verification. |
| OPS-01 | P1 (pilot blocker) | PurchaseOrders.jsx lines 89,98,119,146,292 and PurchaseOrderTab.jsx line 57 use direct entity updates. BrandsPreparationReviews.jsx uses existing review RPC, not later lifecycle operations. | Add staff workflow adapter and state-specific buttons, idempotency keys, pending/error/retry and cache invalidation. Legacy order controls must not bypass managed workflow; regression test unrelated OPPS/Quick Solution operations. |
| PERM-01 | P1 (pilot blocker) | Rehearsal generally requires admin/manager + active owner/admin/manager membership. Existing staff restriction and QS workspace policies are RESTRICTIVE; do not treat them as permissive. | Define least-privilege per-action roles with exact tenant checks, separation-of-duty staffing, explicit grants, and actor-specific negative tests. Review SECURITY DEFINER functions and avoid granting private tables. |
| TRACK-01 | P1 | Retail mirror pending-payment conflict; customer-facing tracking still outstanding. | Build safe customer projection scoped by verified account/merchant/order ownership, no supplier/internal cost, no checkout or new payment creation. Test Accounts/XOS and cross-client denial. |
| EXC-01 | P1 (operational pilot blocker) | Failed quality inspection is terminal hold; no return, cancellation, damage replacement or reinspection flow. Single parcel, fixed receiving location, staff-attested fulfilment destination/evidence. | Explicit exception handling or documented stop-and-escalate process for tightly scoped pilot; validate recipient/destination against accepted fulfilment instructions and reconcile shipping costs; no unverified courier events. |
| EXT-01 | P2 | Printing, embroidery, saved/custom product scope, consolidated purchases, multiparcel and direct merchant fulfilment not in single-order blank pilot. | Defer until core pilot is safe. |

## Tested security correction (rollback only)
```sql
begin;
alter view public.inventory_variant_availability_v set (security_invoker=true);
revoke all on public.inventory_variant_availability_v from anon,public;
-- role probes: anon query denied; existing authenticated admin retains all expected rows in their Joint X tenant.
rollback;
```
This does not address the complete INV-01 availability semantics or prove all role combinations. Do not apply the entire picking candidate simply to fix the view exposure. References: https://supabase.com/docs/guides/database/postgres/row-level-security and https://supabase.com/docs/guides/database/views.

## Rollout sequence
1. Isolated inventory visibility fix and role regression; separate production approval and schema check.
2. Invoice-owned finance authority + lifecycle projection, payment provenance and exceptions.
3. Shared stock concurrency and direct-write protections, freeze accepted data, permissions and tenant matrix.
4. Consolidate review SQL into deployable, feature-gated migrations and run complete tests on a clean staging restore; regression of normal OPPS, café, existing orders and invoices; verify migration disable strategy, backup, advisors and observability.
5. Implement staff read-only lifecycle projection first; then guarded mutations one by one. Existing order status buttons must not bypass managed operations.
6. Customer status read model in Accounts/XOS, with no payment duplication or sensitive fields.
7. Explicit go/no-go for a small blank-only pilot; feature switch off by default. No real purchases, provider bookings or payment writes until separately approved. Monitor failures, ledger anomalies and stuck orders. Expand only after pilot review.

## Audit bounds
This was a targeted staging schema, role and source-code audit, not an exhaustive penetration test, production inspection, real multi-session test or browser regression. The proposed priority and phased rollout are recommendations, not confirmed operating policy. No SQL correction was installed permanently.
