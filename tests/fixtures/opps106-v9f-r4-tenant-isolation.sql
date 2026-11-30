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
        SELECT 1 FROM auth.users
        WHERE id='00000000-0000-4000-8000-000000000099'
    ) THEN
        RAISE EXCEPTION 'TEST_USER_ALREADY_EXISTS';
    END IF;

    IF (
        SELECT count(*) FROM public.tenants
        WHERE slug IN ('quick-solution','joint-x')
          AND status='active'
    )<>2 THEN
        RAISE EXCEPTION 'TENANT_FIXTURES_INVALID';
    END IF;
END
$guard$;

-- Temporary synthetic identity.

INSERT INTO auth.users (
    id,
    aud,
    role,
    email,
    raw_app_meta_data,
    raw_user_meta_data,
    created_at,
    updated_at
)
VALUES (
    '00000000-0000-4000-8000-000000000099',
    'authenticated',
    'authenticated',
    'opps106-v9f-test@example.invalid',
    '{}'::jsonb,
    '{}'::jsonb,
    now(),
    now()
);

-- TEST 1: Staff belonging only to Joint X.

INSERT INTO public.tenant_memberships (
    tenant_id,auth_user_id,tenant_role,status
)
SELECT
    id,
    '00000000-0000-4000-8000-000000000099',
    'admin',
    'active'
FROM public.tenants
WHERE slug='joint-x';

SET LOCAL SESSION AUTHORIZATION authenticator;
SET LOCAL ROLE authenticated;

SET LOCAL request.jwt.claim.role='authenticated';
SET LOCAL request.jwt.claim.sub=
'00000000-0000-4000-8000-000000000099';

SET LOCAL request.jwt.claims=
'{"role":"authenticated","sub":"00000000-0000-4000-8000-000000000099","email":"opps106-v9f-test@example.invalid"}';

DO $test$
DECLARE
    r jsonb;
BEGIN
    IF current_user<>'authenticated'
       OR session_user<>'authenticator'
    THEN
        RAISE EXCEPTION 'INVALID_TEST_CONTEXT';
    END IF;

    BEGIN
        r:=public.qs_staff_payment_state(
            '00000000-0000-4000-8000-000000000032'
        );
        RAISE EXCEPTION 'CROSS_TENANT_ACCESS_FAILED';
    EXCEPTION
        WHEN insufficient_privilege THEN
            RAISE NOTICE 'PASS 1: Cross-tenant access denied';
    END;
END
$test$;

RESET ROLE;
RESET SESSION AUTHORIZATION;

-- TEST 2: Suspended Cafe membership.

INSERT INTO public.tenant_memberships (
    tenant_id,auth_user_id,tenant_role,status
)
SELECT
    id,
    '00000000-0000-4000-8000-000000000099',
    'counter_staff',
    'suspended'
FROM public.tenants
WHERE slug='quick-solution';

SET LOCAL SESSION AUTHORIZATION authenticator;
SET LOCAL ROLE authenticated;

DO $test$
DECLARE
    r jsonb;
BEGIN
    BEGIN
        r:=public.qs_staff_payment_state(
            '00000000-0000-4000-8000-000000000032'
        );
        RAISE EXCEPTION 'SUSPENDED_ACCESS_FAILED';
    EXCEPTION
        WHEN insufficient_privilege THEN
            RAISE NOTICE 'PASS 2: Suspended staff denied';
    END;
END
$test$;

RESET ROLE;
RESET SESSION AUTHORIZATION;

-- TEST 3: Active member without payment permission.

UPDATE public.tenant_memberships
SET tenant_role='member',status='active'
WHERE auth_user_id=
'00000000-0000-4000-8000-000000000099'
AND tenant_id=(
    SELECT id FROM public.tenants
    WHERE slug='quick-solution'
);

SET LOCAL SESSION AUTHORIZATION authenticator;
SET LOCAL ROLE authenticated;

DO $test$
DECLARE
    r jsonb;
BEGIN
    BEGIN
        r:=public.qs_staff_payment_state(
            '00000000-0000-4000-8000-000000000032'
        );
        RAISE EXCEPTION 'MEMBER_ACCESS_FAILED';
    EXCEPTION
        WHEN insufficient_privilege THEN
            RAISE NOTICE 'PASS 3: Member without payment permission denied';
    END;
END
$test$;

RESET ROLE;
RESET SESSION AUTHORIZATION;

-- TEST 4: Authorized Cafe counter staff.

UPDATE public.tenant_memberships
SET tenant_role='counter_staff'
WHERE auth_user_id=
'00000000-0000-4000-8000-000000000099'
AND tenant_id=(
    SELECT id FROM public.tenants
    WHERE slug='quick-solution'
);

SET LOCAL SESSION AUTHORIZATION authenticator;
SET LOCAL ROLE authenticated;

DO $test$
DECLARE
    r jsonb;
BEGIN
    r:=public.qs_staff_payment_state(
        '00000000-0000-4000-8000-000000000032'
    );

    IF r->>'orderId' IS DISTINCT FROM
       '00000000-0000-4000-8000-000000000032'
       OR (r->>'cafePaid')::numeric IS DISTINCT FROM 60
    THEN
        RAISE EXCEPTION 'COUNTER_ACCESS_FAILED: %',r;
    END IF;

    RAISE NOTICE 'PASS 4: Authorized counter staff access';
END
$test$;

RESET ROLE;
RESET SESSION AUTHORIZATION;

-- TEST 5: Authorized Finance staff through OPPS.

UPDATE public.tenant_memberships
SET tenant_role='finance'
WHERE auth_user_id=
'00000000-0000-4000-8000-000000000099'
AND tenant_id=(
    SELECT id FROM public.tenants
    WHERE slug='quick-solution'
);

SET LOCAL SESSION AUTHORIZATION authenticator;
SET LOCAL ROLE authenticated;

DO $test$
DECLARE
    r jsonb;
BEGIN
    r:=public.qs_opps_staff_payment_state(
        'eeeeeeee-eeee-4eee-8eee-eeeeeeeeee32'
    );

    IF r->>'orderId' IS DISTINCT FROM
       '00000000-0000-4000-8000-000000000032'
       OR (r->>'cafePaid')::numeric IS DISTINCT FROM 60
    THEN
        RAISE EXCEPTION 'FINANCE_ACCESS_FAILED: %',r;
    END IF;

    RAISE NOTICE 'PASS 5: Authorized OPPS Finance access';
END
$test$;

RESET ROLE;
RESET SESSION AUTHORIZATION;

SELECT 'V9F-R4 COMPLETE' AS result;

ROLLBACK;