BEGIN;

SET LOCAL lock_timeout='5s';
SET LOCAL statement_timeout='30s';

DO $guard$
BEGIN
    IF current_database()<>'opps106_concurrency_v7'
       OR current_user<>'supabase_admin'
       OR EXISTS (
           SELECT 1 FROM qr_payments.issuance_controls
           WHERE enabled
       )
       OR EXISTS (
           SELECT 1 FROM qr_payments.live_gateway_policy
           WHERE enabled
       )
    THEN
        RAISE EXCEPTION 'UNSAFE_TEST_ENVIRONMENT';
    END IF;

    IF EXISTS (
        SELECT 1 FROM qr_payments.unmatched_captures
        WHERE gateway_payment_id='OPPS106-V10B-UNMATCHED-001'
    )
    OR EXISTS (
        SELECT 1 FROM commerce.service_orders
        WHERE id='00000000-0000-4000-8000-000000000991'
    )
    OR EXISTS (
        SELECT 1 FROM qr_payments.payment_requests
        WHERE id='00000000-0000-4000-8000-000000000992'
    )
    OR EXISTS (
        SELECT 1 FROM commerce.service_order_payments
        WHERE pf_payment_id='OPPS106-V10B-UNMATCHED-001'
    )
    THEN
        RAISE EXCEPTION 'SYNTHETIC_FIXTURE_COLLISION';
    END IF;

    RAISE NOTICE 'PASS: Offline safety checks';
END
$guard$;

CREATE TEMP TABLE v10b_baseline AS
SELECT
    (SELECT count(*) FROM commerce.service_order_payments)
        AS receipts,
    (SELECT count(*) FROM public.transactions)
        AS finance_records,
    (SELECT count(*) FROM public.invoice_payments)
        AS invoice_allocations,
    (SELECT count(*) FROM qr_payments.payment_exceptions)
        AS exceptions,
    (SELECT count(*) FROM qr_payments.unmatched_captures)
        AS unmatched;

SET LOCAL SESSION AUTHORIZATION authenticator;
SET LOCAL ROLE service_role;

SET LOCAL request.jwt.claim.role='service_role';
SET LOCAL request.jwt.claims='{"role":"service_role"}';

DO $capture$
DECLARE
    r jsonb;
    q uuid := '00000000-0000-4000-8000-000000000992';
    o uuid := '00000000-0000-4000-8000-000000000991';
    t uuid := 'a13674aa-0d62-499e-830d-a54079040026';
BEGIN

    IF current_user<>'service_role'
       OR session_user<>'authenticator'
    THEN
        RAISE EXCEPTION 'INVALID_BACKEND_CONTEXT';
    END IF;

    RAISE NOTICE 'PASS B1: Trusted backend context';

    r := public.qs_opps106_quarantine_verified_qr_capture(
        q,o,t,6000,
        'OPPS106-V10B-UNMATCHED-001',
        'GATEWAY_PROVENANCE_MISMATCH'
    );

    IF r->>'ok' IS DISTINCT FROM 'true'
       OR r->>'status' IS DISTINCT FROM 'review_required'
    THEN
        RAISE EXCEPTION 'UNMATCHED_CAPTURE_FAILED: %',r;
    END IF;

    RAISE NOTICE 'PASS B2: Unmatched capture accepted for review';

    r := public.qs_opps106_quarantine_verified_qr_capture(
        q,o,t,6000,
        'OPPS106-V10B-UNMATCHED-001',
        'GATEWAY_PROVENANCE_MISMATCH'
    );

    IF r->>'ok' IS DISTINCT FROM 'true'
       OR r->>'status' IS DISTINCT FROM 'review_required'
    THEN
        RAISE EXCEPTION 'QUARANTINE_REPLAY_FAILED: %',r;
    END IF;

    RAISE NOTICE 'PASS B3: Repeated notification handled safely';

END
$capture$;

RESET ROLE;
RESET SESSION AUTHORIZATION;

DO $integrity$
BEGIN
    IF (
        SELECT count(*)
        FROM qr_payments.unmatched_captures
        WHERE gateway_payment_id='OPPS106-V10B-UNMATCHED-001'
    )<>1 THEN
        RAISE EXCEPTION 'UNMATCHED_CAPTURE_NOT_UNIQUE';
    END IF;

    RAISE NOTICE 'PASS B4: Exactly one unmatched capture';

    IF NOT EXISTS (
        SELECT 1
        FROM qr_payments.unmatched_captures
        WHERE gateway_payment_id='OPPS106-V10B-UNMATCHED-001'
        AND amount_cents=6000
        AND reason='QR_IDENTITY_MISMATCH'
        AND claimed_request_id=
            '00000000-0000-4000-8000-000000000992'
        AND claimed_target_id=
            '00000000-0000-4000-8000-000000000991'
        AND claimed_tenant_id=
            'a13674aa-0d62-499e-830d-a54079040026'
    ) THEN
        RAISE EXCEPTION 'CAPTURE_EVIDENCE_INCORRECT';
    END IF;

    RAISE NOTICE 'PASS B5: Capture evidence preserved';

    IF (
        SELECT count(*) FROM commerce.service_order_payments
    )<>(SELECT receipts FROM v10b_baseline)
    THEN
        RAISE EXCEPTION 'CANONICAL_RECEIPT_COUNT_CHANGED';
    END IF;

    RAISE NOTICE 'PASS B6: Canonical receipt count unchanged';

    IF (
        SELECT count(*) FROM public.transactions
    )<>(SELECT finance_records FROM v10b_baseline)
    THEN
        RAISE EXCEPTION 'FINANCE_COUNT_CHANGED';
    END IF;

    RAISE NOTICE 'PASS B7: Finance transaction count unchanged';

    IF (
        SELECT count(*) FROM public.invoice_payments
    )<>(SELECT invoice_allocations FROM v10b_baseline)
    THEN
        RAISE EXCEPTION 'INVOICE_ALLOCATION_COUNT_CHANGED';
    END IF;

    RAISE NOTICE 'PASS B8: Invoice allocation count unchanged';

    IF (
        SELECT count(*) FROM qr_payments.payment_exceptions
    )<>(SELECT exceptions FROM v10b_baseline)
    OR (
        SELECT count(*) FROM qr_payments.unmatched_captures
    )<>(SELECT unmatched+1 FROM v10b_baseline)
    THEN
        RAISE EXCEPTION 'INCORRECT_QUARANTINE_REGISTER';
    END IF;

    RAISE NOTICE 'PASS B9: Correct quarantine register used';

    RAISE NOTICE 'OPPS106 V10-B-R1 PASSED';
END
$integrity$;

SELECT
    gateway_payment_id,
    amount_cents,
    reason,
    claimed_type
FROM qr_payments.unmatched_captures
WHERE gateway_payment_id='OPPS106-V10B-UNMATCHED-001';

ROLLBACK;