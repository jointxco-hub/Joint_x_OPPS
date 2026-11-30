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
        SELECT 1 FROM commerce.service_orders
        WHERE id='00000000-0000-4000-8000-000000000041'
    )
    OR EXISTS (
        SELECT 1 FROM qr_payments.payment_requests
        WHERE id='00000000-0000-4000-8000-000000000941'
    )
    OR EXISTS (
        SELECT 1 FROM qr_payments.unmatched_captures
        WHERE gateway_payment_id LIKE 'OPPS106-V10C-%'
    )
    OR EXISTS (
        SELECT 1 FROM commerce.service_order_payments
        WHERE pf_payment_id LIKE 'OPPS106-V10C-%'
    )
    THEN
        RAISE EXCEPTION 'FIXTURE_COLLISION';
    END IF;

    RAISE NOTICE 'PASS: Offline safety checks';
END
$guard$;

INSERT INTO commerce.service_orders (
    id,
    tenant_id,
    order_number,
    customer_name,
    idempotency_key,
    status,
    channel,
    payment_status,
    subtotal,
    fulfilment_fee,
    total_amount,
    fulfilment_type
)
VALUES (
    '00000000-0000-4000-8000-000000000041',
    'a13674aa-0d62-499e-830d-a54079040026',
    'OPPS106-V10C-41',
    'Synthetic V10 amount mismatch',
    'OPPS106-V10C-ORDER-41',
    'submitted',
    'counter',
    'unpaid',
    60,
    0,
    60,
    'cafe'
);

INSERT INTO qr_payments.payment_requests (
    id,
    tenant_id,
    target_type,
    target_id,
    operation_key,
    amount_cents,
    currency_code,
    status,
    checkout_url,
    created_at,
    updated_at,
    expires_at
)
VALUES (
    '00000000-0000-4000-8000-000000000941',
    'a13674aa-0d62-499e-830d-a54079040026',
    'cafe_order',
    '00000000-0000-4000-8000-000000000041',
    'OPPS106-V10C-QR-41',
    6000,
    'ZAR',
    'active',
    'https://example.invalid/offline-rehearsal',
    now(),
    now(),
    now()+interval '15 minutes'
);

CREATE TEMP TABLE v10c_baseline AS
SELECT
    (
        SELECT to_jsonb(o)
        FROM commerce.service_orders o
        WHERE id='00000000-0000-4000-8000-000000000041'
    ) AS order_state,
    (
        SELECT to_jsonb(q)
        FROM qr_payments.payment_requests q
        WHERE id='00000000-0000-4000-8000-000000000941'
    ) AS request_state,
    (SELECT count(*) FROM commerce.service_order_payments)
        AS receipts,
    (SELECT count(*) FROM public.transactions)
        AS finance_records,
    (SELECT count(*) FROM public.invoice_payments)
        AS allocations,
    (SELECT count(*) FROM qr_payments.unmatched_captures)
        AS unmatched,
    (SELECT count(*) FROM qr_payments.payment_exceptions)
        AS exceptions;

SET LOCAL SESSION AUTHORIZATION authenticator;
SET LOCAL ROLE service_role;

SET LOCAL request.jwt.claim.role='service_role';
SET LOCAL request.jwt.claims='{"role":"service_role"}';

DO $amounts$
DECLARE
    r jsonb;
    q uuid := '00000000-0000-4000-8000-000000000941';
    o uuid := '00000000-0000-4000-8000-000000000041';
    t uuid := 'a13674aa-0d62-499e-830d-a54079040026';
BEGIN
    IF current_user<>'service_role'
       OR session_user<>'authenticator'
    THEN
        RAISE EXCEPTION 'INVALID_BACKEND_CONTEXT';
    END IF;

    r := public.qs_opps106_settle_counter_qr_live_candidate(
        q,o,t,5900,
        'OPPS106-V10C-UNDER',
        '{}'::jsonb
    );

    IF r->>'ok' IS DISTINCT FROM 'true'
       OR r->>'status' IS DISTINCT FROM 'review_required'
    THEN
        RAISE EXCEPTION 'UNDERPAYMENT_NOT_QUARANTINED: %',r;
    END IF;

    RAISE NOTICE 'PASS C1: Underpayment quarantined';

    r := public.qs_opps106_settle_counter_qr_live_candidate(
        q,o,t,6100,
        'OPPS106-V10C-OVER',
        '{}'::jsonb
    );

    IF r->>'ok' IS DISTINCT FROM 'true'
       OR r->>'status' IS DISTINCT FROM 'review_required'
    THEN
        RAISE EXCEPTION 'OVERPAYMENT_NOT_QUARANTINED: %',r;
    END IF;

    RAISE NOTICE 'PASS C2: Overpayment quarantined';

    r := public.qs_opps106_settle_counter_qr_live_candidate(
        q,o,t,5900,
        'OPPS106-V10C-UNDER',
        '{}'::jsonb
    );

    IF r->>'ok' IS DISTINCT FROM 'true'
       OR r->>'status' IS DISTINCT FROM 'review_required'
    THEN
        RAISE EXCEPTION 'REPLAY_FAILED: %',r;
    END IF;

    RAISE NOTICE 'PASS C3: Underpayment replay handled';

END
$amounts$;

RESET ROLE;
RESET SESSION AUTHORIZATION;

DO $integrity$
BEGIN

    IF NOT EXISTS (
        SELECT 1 FROM qr_payments.unmatched_captures
        WHERE gateway_payment_id='OPPS106-V10C-UNDER'
        AND amount_cents=5900
        AND reason='QR_IDENTITY_MISMATCH'
        AND claimed_request_id=
            '00000000-0000-4000-8000-000000000941'
        AND claimed_target_id=
            '00000000-0000-4000-8000-000000000041'
    ) THEN
        RAISE EXCEPTION 'UNDERPAYMENT_EVIDENCE_MISSING';
    END IF;

    RAISE NOTICE 'PASS C4: R59 capture preserved';

    IF NOT EXISTS (
        SELECT 1 FROM qr_payments.unmatched_captures
        WHERE gateway_payment_id='OPPS106-V10C-OVER'
        AND amount_cents=6100
        AND reason='QR_IDENTITY_MISMATCH'
        AND claimed_request_id=
            '00000000-0000-4000-8000-000000000941'
        AND claimed_target_id=
            '00000000-0000-4000-8000-000000000041'
    ) THEN
        RAISE EXCEPTION 'OVERPAYMENT_EVIDENCE_MISSING';
    END IF;

    RAISE NOTICE 'PASS C5: R61 capture preserved';

    IF (
        SELECT count(*)
        FROM qr_payments.unmatched_captures
        WHERE gateway_payment_id LIKE 'OPPS106-V10C-%'
    )<>2 THEN
        RAISE EXCEPTION 'DUPLICATE_CAPTURE_RECORD';
    END IF;

    RAISE NOTICE 'PASS C6: Exactly two unique captures';

    IF (
        SELECT to_jsonb(o)
        FROM commerce.service_orders o
        WHERE id='00000000-0000-4000-8000-000000000041'
    ) IS DISTINCT FROM (
        SELECT order_state FROM v10c_baseline
    ) THEN
        RAISE EXCEPTION 'ORDER_STATE_CHANGED';
    END IF;

    RAISE NOTICE 'PASS C7: Complete order state unchanged';

    IF (
        SELECT to_jsonb(q)
        FROM qr_payments.payment_requests q
        WHERE id='00000000-0000-4000-8000-000000000941'
    ) IS DISTINCT FROM (
        SELECT request_state FROM v10c_baseline
    ) THEN
        RAISE EXCEPTION 'QR_REQUEST_CHANGED';
    END IF;

    RAISE NOTICE 'PASS C8: Complete QR request state unchanged';

    IF (
        SELECT count(*) FROM commerce.service_order_payments
    )<>(SELECT receipts FROM v10c_baseline)
    OR (
        SELECT count(*) FROM public.transactions
    )<>(SELECT finance_records FROM v10c_baseline)
    OR (
        SELECT count(*) FROM public.invoice_payments
    )<>(SELECT allocations FROM v10c_baseline)
    THEN
        RAISE EXCEPTION 'FINANCIAL_RECORD_COUNT_CHANGED';
    END IF;

    RAISE NOTICE 'PASS C9: Financial record counts unchanged';

    IF (
        SELECT count(*) FROM qr_payments.unmatched_captures
    )<>(SELECT unmatched+2 FROM v10c_baseline)
    OR (
        SELECT count(*) FROM qr_payments.payment_exceptions
    )<>(SELECT exceptions FROM v10c_baseline)
    THEN
        RAISE EXCEPTION 'UNEXPECTED_QUARANTINE_STATE';
    END IF;

    RAISE NOTICE 'PASS C10: Existing quarantine routing verified';

    RAISE NOTICE 'OPPS106 V10-C-R1 PASSED';

END
$integrity$;

SELECT gateway_payment_id,amount_cents,reason
FROM qr_payments.unmatched_captures
WHERE gateway_payment_id LIKE 'OPPS106-V10C-%'
ORDER BY gateway_payment_id;

ROLLBACK;