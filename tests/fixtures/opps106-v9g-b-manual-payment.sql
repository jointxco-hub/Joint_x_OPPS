BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';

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
        WHERE id IN (
            '00000000-0000-4000-8000-000000000033',
            '00000000-0000-4000-8000-000000000034',
            '00000000-0000-4000-8000-000000000035'
        )
    ) OR EXISTS (
        SELECT 1 FROM auth.users
        WHERE id='00000000-0000-4000-8000-000000000099'
    ) THEN
        RAISE EXCEPTION 'TEST_FIXTURE_COLLISION';
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM public.tenants
        WHERE id='a13674aa-0d62-499e-830d-a54079040026'
          AND slug='quick-solution'
          AND status='active'
    ) THEN
        RAISE EXCEPTION 'INVALID_CAFE_TENANT';
    END IF;

    RAISE NOTICE 'Local rehearsal safety checks passed';
END
$guard$;

INSERT INTO auth.users (
    id,aud,role,email,
    raw_app_meta_data,raw_user_meta_data,
    created_at,updated_at
)
VALUES (
    '00000000-0000-4000-8000-000000000099',
    'authenticated','authenticated',
    'opps106-v9g-test@example.invalid',
    '{}'::jsonb,'{}'::jsonb,
    now(),now()
);

INSERT INTO public.tenant_memberships (
    tenant_id,auth_user_id,tenant_role,status
)
VALUES (
    'a13674aa-0d62-499e-830d-a54079040026',
    '00000000-0000-4000-8000-000000000099',
    'counter_staff','active'
);

INSERT INTO commerce.service_orders (
    id,tenant_id,order_number,customer_name,
    channel,status,payment_status,
    subtotal,fulfilment_fee,total_amount,
    fulfilment_type,idempotency_key
)
SELECT
    ('00000000-0000-4000-8000-' ||
        lpad(i::text,12,'0'))::uuid,
    'a13674aa-0d62-499e-830d-a54079040026',
    'OPPS106-V9G-'||i,
    'Synthetic Test Customer',
    'counter','submitted','unpaid',
    60,0,60,'cafe','OPPS106-V9G-'||i
FROM generate_series(33,35) i;

INSERT INTO commerce.service_order_payments (
    tenant_id,service_order_id,
    provider,status,amount
)
VALUES (
    'a13674aa-0d62-499e-830d-a54079040026',
    '00000000-0000-4000-8000-000000000035',
    'payfast','pending',60
);

SET LOCAL SESSION AUTHORIZATION authenticator;
SET LOCAL ROLE authenticated;

SET LOCAL request.jwt.claim.role='authenticated';
SET LOCAL request.jwt.claim.sub=
'00000000-0000-4000-8000-000000000099';

SET LOCAL request.jwt.claims=
'{"role":"authenticated","sub":"00000000-0000-4000-8000-000000000099","email":"opps106-v9g-test@example.invalid"}';

DO $test$
DECLARE
    o33 uuid := '00000000-0000-4000-8000-000000000033';
    o35 uuid := '00000000-0000-4000-8000-000000000035';
    k33 uuid := '00000000-0000-4000-8000-000000000933';
    r jsonb;
    first_receipt text;
BEGIN
    IF current_user<>'authenticated'
       OR session_user<>'authenticator'
    THEN
        RAISE EXCEPTION 'INVALID_STAFF_CONTEXT';
    END IF;

    r:=public.qs_staff_payment_state(o33);

    IF (r->>'balanceDue')::numeric
       IS DISTINCT FROM 60
       OR r->>'reviewRequired'
       IS DISTINCT FROM 'false'
    THEN
        RAISE EXCEPTION 'INITIAL_BALANCE_FAILED: %',r;
    END IF;

    RAISE NOTICE 'PASS 1: Initial balance R60';

    r:=public.qs_record_staff_payment(
        o33,'cash',60,NULL,k33
    );

    first_receipt:=r->>'receiptId';

    IF first_receipt IS NULL
       OR r->>'replayed' IS DISTINCT FROM 'false'
    THEN
        RAISE EXCEPTION 'CASH_PAYMENT_FAILED: %',r;
    END IF;

    RAISE NOTICE 'PASS 2: Authorized cash payment';

    r:=public.qs_record_staff_payment(
        o33,'cash',60,NULL,k33
    );

    IF r->>'receiptId' IS DISTINCT FROM first_receipt
       OR r->>'replayed' IS DISTINCT FROM 'true'
    THEN
        RAISE EXCEPTION 'REPLAY_FAILED: %',r;
    END IF;

    RAISE NOTICE 'PASS 3: Original receipt reused';

    BEGIN
        r:=public.qs_record_staff_payment(
            o33,'cash',59,NULL,k33
        );

        RAISE EXCEPTION 'CHANGED_RETRY_ACCEPTED';

    EXCEPTION WHEN raise_exception THEN
        IF SQLERRM IS DISTINCT FROM
            'Payment retry details differ from the saved receipt'
        THEN
            RAISE;
        END IF;

        RAISE NOTICE 'PASS 4: Changed retry rejected';
    END;

    r:=public.qs_staff_payment_state(o33);

    IF (r->>'balanceDue')::numeric
       IS DISTINCT FROM 0
       OR (r->>'cafePaid')::numeric
       IS DISTINCT FROM 60
    THEN
        RAISE EXCEPTION 'FINAL_BALANCE_FAILED: %',r;
    END IF;

    RAISE NOTICE 'PASS 5: Cash balance R0';

    BEGIN
        r:=public.qs_record_staff_payment(
            o35,'cash',60,NULL,
            '00000000-0000-4000-8000-000000000935'
        );

        RAISE EXCEPTION 'PENDING_PAYFAST_BYPASSED';

    EXCEPTION WHEN raise_exception THEN
        IF SQLERRM IS DISTINCT FROM
            'An online payment is pending. Resolve it before recording a manual receipt'
        THEN
            RAISE;
        END IF;

        RAISE NOTICE 'PASS 6: Pending PayFast blocks cash';
    END;
END
$test$;

RESET ROLE;
RESET SESSION AUTHORIZATION;

UPDATE public.tenant_memberships
SET tenant_role='finance'
WHERE auth_user_id=
'00000000-0000-4000-8000-000000000099'
AND tenant_id=
'a13674aa-0d62-499e-830d-a54079040026';

SET LOCAL SESSION AUTHORIZATION authenticator;
SET LOCAL ROLE authenticated;

DO $test$
DECLARE
    r jsonb;
BEGIN
    IF current_user<>'authenticated'
       OR session_user<>'authenticator'
    THEN
        RAISE EXCEPTION 'INVALID_FINANCE_CONTEXT';
    END IF;

    r:=public.qs_record_staff_payment(
        '00000000-0000-4000-8000-000000000034',
        'eft',60,'OPPS106-V9G-EFT',
        '00000000-0000-4000-8000-000000000934'
    );

    IF r->>'receiptId' IS NULL
       OR r->>'replayed' IS DISTINCT FROM 'false'
    THEN
        RAISE EXCEPTION 'EFT_RECORDING_FAILED: %',r;
    END IF;

    RAISE NOTICE 'PASS 7: Authorized Finance EFT';
END
$test$;

RESET ROLE;
RESET SESSION AUTHORIZATION;

DO $verify$
DECLARE
    o33 uuid := '00000000-0000-4000-8000-000000000033';
    o34 uuid := '00000000-0000-4000-8000-000000000034';
    o35 uuid := '00000000-0000-4000-8000-000000000035';
BEGIN
    IF (
        SELECT count(*)
        FROM commerce.service_order_payments
        WHERE service_order_id=o33
    )<>1 OR NOT EXISTS (
        SELECT 1 FROM commerce.service_order_payments
        WHERE service_order_id=o33
          AND provider='cash'
          AND status='completed'
          AND amount=60
          AND recorded_by=
            '00000000-0000-4000-8000-000000000099'
    ) THEN
        RAISE EXCEPTION 'CASH_RECEIPT_INTEGRITY_FAILED';
    END IF;

    RAISE NOTICE 'PASS 8: Exactly one cash receipt';

    IF (
        SELECT count(*)
        FROM commerce.service_order_payments
        WHERE service_order_id=o34
    )<>1 OR NOT EXISTS (
        SELECT 1 FROM commerce.service_order_payments
        WHERE service_order_id=o34
          AND provider='eft'
          AND status='completed'
          AND amount=60
          AND staff_reference='OPPS106-V9G-EFT'
    ) THEN
        RAISE EXCEPTION 'EFT_RECEIPT_INTEGRITY_FAILED';
    END IF;

    RAISE NOTICE 'PASS 9: Exactly one EFT receipt';

    IF (
        SELECT count(*)
        FROM public.transactions
        WHERE qs_service_order_id IN (o33,o34)
    )<>2 OR (
        SELECT coalesce(sum(amount),0)
        FROM public.transactions
        WHERE qs_service_order_id IN (o33,o34)
          AND type='income'
          AND source='quick_solution'
          AND payment_status='completed'
    )<>120 OR NOT EXISTS (
        SELECT 1 FROM public.transactions
        WHERE qs_service_order_id=o33
          AND payment_method='cash'
          AND amount=60
    ) OR NOT EXISTS (
        SELECT 1 FROM public.transactions
        WHERE qs_service_order_id=o34
          AND payment_method='eft'
          AND amount=60
    ) THEN
        RAISE EXCEPTION 'FINANCE_PROJECTION_FAILED';
    END IF;

    RAISE NOTICE 'PASS 10: Finance projected R120 once';

    IF (
        SELECT count(*)
        FROM commerce.service_order_payments
        WHERE service_order_id=o35
    )<>1 OR NOT EXISTS (
        SELECT 1 FROM commerce.service_order_payments
        WHERE service_order_id=o35
          AND provider='payfast'
          AND status='pending'
          AND amount=60
    ) OR EXISTS (
        SELECT 1 FROM public.transactions
        WHERE qs_service_order_id=o35
    ) THEN
        RAISE EXCEPTION 'PENDING_PAYMENT_INTEGRITY_FAILED';
    END IF;

    RAISE NOTICE 'PASS 11: Pending payment preserved';

    IF (
        SELECT count(*)
        FROM commerce.service_orders
        WHERE id IN (o33,o34)
          AND payment_status='paid'
    )<>2 OR NOT EXISTS (
        SELECT 1 FROM commerce.service_orders
        WHERE id=o35 AND payment_status='unpaid'
    ) THEN
        RAISE EXCEPTION 'ORDER_STATUS_FAILED';
    END IF;

    RAISE NOTICE 'PASS 12: Correct order payment statuses';

    RAISE NOTICE 'OPPS106 V9G-B PASSED';
END
$verify$;

ROLLBACK;