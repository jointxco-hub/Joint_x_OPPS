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

    RAISE NOTICE 'PASS: Safety checks';
END
$guard$;

REVOKE EXECUTE ON FUNCTION
public.record_xlab_payfast_itn(
    uuid,text,text,text,numeric,jsonb
)
FROM PUBLIC,anon,authenticated;

REVOKE EXECUTE ON FUNCTION
public.record_xlab_payfast_itn(
    uuid,text,text,text,numeric,jsonb,text
)
FROM PUBLIC,anon,authenticated;

REVOKE EXECUTE ON FUNCTION
public.qs_apply_quick_solution_payment(
    uuid,numeric,text,jsonb
)
FROM PUBLIC,anon,authenticated;

GRANT EXECUTE ON FUNCTION
public.record_xlab_payfast_itn(
    uuid,text,text,text,numeric,jsonb
)
TO service_role;

GRANT EXECUTE ON FUNCTION
public.record_xlab_payfast_itn(
    uuid,text,text,text,numeric,jsonb,text
)
TO service_role;

GRANT EXECUTE ON FUNCTION
public.qs_apply_quick_solution_payment(
    uuid,numeric,text,jsonb
)
TO service_role;

REVOKE EXECUTE ON FUNCTION
public.qs_record_staff_payment(
    uuid,text,numeric,text,uuid
)
FROM PUBLIC,anon;

REVOKE EXECUTE ON FUNCTION
public.qs_opps_record_staff_payment(
    uuid,text,numeric,text,uuid
)
FROM PUBLIC,anon;

GRANT EXECUTE ON FUNCTION
public.qs_record_staff_payment(
    uuid,text,numeric,text,uuid
)
TO authenticated;

GRANT EXECUTE ON FUNCTION
public.qs_opps_record_staff_payment(
    uuid,text,numeric,text,uuid
)
TO authenticated;

DO $verify$
DECLARE
    f record;
    tested integer := 0;
BEGIN
    FOR f IN
        SELECT p.oid,p.proname,
               p.oid::regprocedure AS signature
        FROM pg_proc p
        JOIN pg_namespace n ON n.oid=p.pronamespace
        WHERE n.nspname='public'
        AND p.proname IN (
            'record_xlab_payfast_itn',
            'qs_apply_quick_solution_payment',
            'qs_record_staff_payment',
            'qs_opps_record_staff_payment'
        )
    LOOP

        IF has_function_privilege(
            'anon',f.oid,'EXECUTE'
        ) THEN
            RAISE EXCEPTION
                'ANONYMOUS_ACCESS_REMAINS: %',f.signature;
        END IF;

        IF f.proname IN (
            'record_xlab_payfast_itn',
            'qs_apply_quick_solution_payment'
        ) THEN

            IF has_function_privilege(
                'authenticated',f.oid,'EXECUTE'
            ) OR NOT has_function_privilege(
                'service_role',f.oid,'EXECUTE'
            ) THEN
                RAISE EXCEPTION
                    'INVALID_GATEWAY_PERMISSIONS: %',
                    f.signature;
            END IF;

        ELSE

            IF NOT has_function_privilege(
                'authenticated',f.oid,'EXECUTE'
            ) THEN
                RAISE EXCEPTION
                    'STAFF_ACCESS_REMOVED: %',
                    f.signature;
            END IF;

        END IF;

        tested := tested+1;

        RAISE NOTICE
            'PASS: Correct permissions for %',
            f.signature;

    END LOOP;

    IF tested<>5 THEN
        RAISE EXCEPTION
            'UNEXPECTED_FUNCTION_COUNT: %',tested;
    END IF;

    RAISE NOTICE 'OPPS106 V9G-G-R1 PASSED';
END
$verify$;

SELECT
    p.oid::regprocedure AS function_name,
    has_function_privilege(
        'anon',p.oid,'EXECUTE'
    ) AS anon_execute,
    has_function_privilege(
        'authenticated',p.oid,'EXECUTE'
    ) AS authenticated_execute,
    has_function_privilege(
        'service_role',p.oid,'EXECUTE'
    ) AS service_execute
FROM pg_proc p
JOIN pg_namespace n ON n.oid=p.pronamespace
WHERE n.nspname='public'
AND p.proname IN (
    'record_xlab_payfast_itn',
    'qs_apply_quick_solution_payment',
    'qs_record_staff_payment',
    'qs_opps_record_staff_payment'
)
ORDER BY p.oid::regprocedure::text;


DO $fixtures$
BEGIN
    IF EXISTS (
        SELECT 1 FROM public.xlab_orders
        WHERE id='00000000-0000-4000-8000-000000000999'
    ) THEN
        RAISE EXCEPTION 'SYNTHETIC_ID_COLLISION';
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM commerce.service_order_payments
        WHERE service_order_id=
            '00000000-0000-4000-8000-000000000032'
        AND provider='payfast'
        AND status='completed'
        AND amount=60
        AND pf_payment_id='OPPS106-CONFLICT-PF-32-A'
    ) THEN
        RAISE EXCEPTION 'MISSING_SYNTHETIC_RECEIPT';
    END IF;
END
$fixtures$;

SET LOCAL SESSION AUTHORIZATION authenticator;
SET LOCAL ROLE service_role;

SET LOCAL request.jwt.claim.role='service_role';
SET LOCAL request.jwt.claims='{"role":"service_role"}';

DO $backend$
DECLARE
    r jsonb;
    missing_id uuid :=
        '00000000-0000-4000-8000-000000000999';
BEGIN

    IF current_user<>'service_role'
       OR session_user<>'authenticator'
       OR current_setting('request.jwt.claim.role')
          <>'service_role'
    THEN
        RAISE EXCEPTION 'INVALID_BACKEND_CONTEXT';
    END IF;

    RAISE NOTICE 'PASS G1: Trusted backend context';

    r := public.record_xlab_payfast_itn(
        missing_id,
        'OPPS106-SYNTHETIC',
        'COMPLETE',
        'OPPS106-TEST-ONLY',
        60,
        '{}'::jsonb
    );

    IF r->>'outcome' IS DISTINCT FROM 'unknown_order'
    THEN
        RAISE EXCEPTION 'XLAB_LEGACY_FAILED: %',r;
    END IF;

    RAISE NOTICE 'PASS G2: XLAB legacy backend callable';

    r := public.record_xlab_payfast_itn(
        missing_id,
        'OPPS106-SYNTHETIC',
        'COMPLETE',
        'OPPS106-TEST-ONLY',
        60,
        '{}'::jsonb,
        'sandbox'
    );

    IF r->>'outcome' IS DISTINCT FROM 'unknown_order'
    THEN
        RAISE EXCEPTION 'XLAB_ENVIRONMENT_FAILED: %',r;
    END IF;

    RAISE NOTICE 'PASS G3: XLAB environment backend callable';

    r := public.qs_apply_quick_solution_payment(
        '00000000-0000-4000-8000-000000000032'::uuid,
        60,
        'OPPS106-CONFLICT-PF-32-A',
        '{}'::jsonb
    );

    IF r->>'ok' IS DISTINCT FROM 'true'
       OR r->>'duplicate' IS DISTINCT FROM 'true'
    THEN
        RAISE EXCEPTION 'CAFE_REPLAY_FAILED: %',r;
    END IF;

    RAISE NOTICE 'PASS G4: Cafe trusted payment replay';

END
$backend$;

RESET ROLE;
RESET SESSION AUTHORIZATION;

DO $integrity$
BEGIN
    IF (
        SELECT count(*)
        FROM commerce.service_order_payments
        WHERE service_order_id=
            '00000000-0000-4000-8000-000000000032'
        AND status='completed'
    )<>1 THEN
        RAISE EXCEPTION 'DUPLICATE_RECEIPT_CREATED';
    END IF;

    RAISE NOTICE 'PASS G5: Canonical receipt remains unique';
    RAISE NOTICE 'OPPS106 V9G-G-R4 PASSED';
END
$integrity$;



RESET request.jwt.claim.role;
RESET request.jwt.claims;
RESET request.jwt.claim.sub;

SELECT current_database(),current_user,session_user;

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
            '00000000-0000-4000-8000-000000000036',
            '00000000-0000-4000-8000-000000000037'
        )
    ) OR EXISTS (
        SELECT 1 FROM auth.users
        WHERE id='00000000-0000-4000-8000-000000000099'
    ) OR EXISTS (
        SELECT 1 FROM public.orders
        WHERE id IN (
            'eeeeeeee-eeee-4eee-8eee-eeeeeeeeee36',
            'eeeeeeee-eeee-4eee-8eee-eeeeeeeeee37'
        )
    ) OR EXISTS (
        SELECT 1 FROM public.opps_invoices
        WHERE id IN (
            'dddddddd-dddd-4ddd-8ddd-dddddddd0036',
            'dddddddd-dddd-4ddd-8ddd-dddddddd0037'
        )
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

    RAISE NOTICE 'V9G-C safety checks passed';
END
$guard$;

CREATE OR REPLACE FUNCTION public.enforce_workspace_order_update_scope()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_old jsonb;
  v_new jsonb;
  v_required_permission text;
  v_target_detail_pipeline text;
  v_is_service_role boolean :=
    coalesce(
      nullif(current_setting('request.jwt.claim.role', true), ''),
      auth.jwt()->>'role',
      ''
    )='service_role';
  v_production_fields_changed boolean := false;
begin
  if not public.is_opps_workspace_tenant(old.tenant_id) then
    return new;
  end if;

  if v_is_service_role then
    return new;
  end if;

  if old.source='quick_solution' then
    v_production_fields_changed :=
      new.production_method is distinct from old.production_method
      or new.production_detail_stage
        is distinct from old.production_detail_stage
      or new.production_client_update
        is distinct from old.production_client_update
      or new.production_internal_note
        is distinct from old.production_internal_note
      or new.production_hold_reason
        is distinct from old.production_hold_reason;

    if v_production_fields_changed
       and not public.has_tenant_permission(
         old.tenant_id,'production.update'
       )
       and not public.has_tenant_permission(
         old.tenant_id,'orders.lifecycle.correct'
       )
    then
      raise exception using
        errcode='42501',
        message='This café role cannot edit internal production workflow.';
    end if;

    if new.status is distinct from old.status then
      v_required_permission := case
        when new.status='cancelled'
          then 'orders.cancel'
        when old.status='confirmed'
             and new.status='in_production'
          then 'orders.lifecycle.start'
        when old.status='in_production'
             and new.status='ready'
          then 'orders.lifecycle.ready'
        when old.status='ready'
             and new.status='shipped'
          then 'orders.lifecycle.handoff'
        when old.status='shipped'
             and new.status='delivered'
          then 'orders.lifecycle.complete'
        else 'orders.lifecycle.correct'
      end;

      if not public.has_tenant_permission(
        old.tenant_id,
        v_required_permission
      ) then
        raise exception using
          errcode='42501',
          message=case
            when v_required_permission='orders.lifecycle.correct'
              then 'This café role cannot reverse, skip, or correct the customer lifecycle.'
            when v_required_permission='orders.cancel'
              then 'This café role cannot cancel orders.'
            else 'This café role cannot perform this lifecycle action.'
          end;
      end if;
    end if;

    if new.production_detail_stage
         is distinct from old.production_detail_stage
       and new.production_detail_stage is not null
    then
      v_target_detail_pipeline :=
        public.qs_pipeline_for_detail_stage(
          new.production_detail_stage
        );

      if v_target_detail_pipeline='ready'
         and not public.has_tenant_permission(
           old.tenant_id,'orders.lifecycle.ready'
         )
      then
        raise exception using
          errcode='42501',
          message='This café role cannot mark an order ready for customer handoff.';
      end if;
    end if;

    if new.pipeline_stage is distinct from old.pipeline_stage then
      v_required_permission := case
        when new.pipeline_stage='ready'
          then 'orders.lifecycle.ready'
        when new.pipeline_stage='dispatched'
          then 'orders.lifecycle.handoff'
        when new.pipeline_stage='complete'
          then 'orders.lifecycle.complete'
        when new.pipeline_stage='received'
             and old.pipeline_stage is distinct from 'received'
          then 'orders.lifecycle.correct'
        else null
      end;

      if v_required_permission is not null
         and not public.has_tenant_permission(
           old.tenant_id,
           v_required_permission
         )
      then
        raise exception using
          errcode='42501',
          message='This café role cannot perform this pipeline transition.';
      end if;
    end if;
  end if;

  -- OPPS106: Receipt-backed financial projection only.
if old.source='quick_solution'
   and public.has_tenant_permission(
       old.tenant_id,'payments.manage'
   )
   and (
       to_jsonb(new) -
       array['deposit_paid','payment_status','updated_at']
   ) = (
       to_jsonb(old) -
       array['deposit_paid','payment_status','updated_at']
   )
   and new.deposit_paid is not null
   and new.deposit_paid > 0
   and new.deposit_paid <= old.total_amount
   and new.deposit_paid >= coalesce(old.deposit_paid,0)
   and new.payment_status = (
       case
           when new.deposit_paid = old.total_amount
               then 'paid'
           else 'pending'
       end
   )
   and (
       select count(*)
       from commerce.service_orders s
       where s.opps_order_id=old.id
         and s.tenant_id=old.tenant_id
   )=1
   and exists (
       select 1
       from commerce.service_orders s
       where s.opps_order_id=old.id
         and s.tenant_id=old.tenant_id
         and s.total_amount=old.total_amount
         and s.payment_status='paid'
         and new.deposit_paid=(
             select coalesce(sum(r.amount),0)
             from commerce.service_order_payments r
             where r.service_order_id=s.id
               and r.tenant_id=s.tenant_id
               and r.status='completed'
         )
         and not exists (
             select 1
             from commerce.service_order_payments r
             where r.service_order_id=s.id
               and r.status='completed'
               and r.tenant_id is distinct from s.tenant_id
         )
         and (
             select count(*)
             from public.transactions tx
             where tx.order_id=old.id
                or tx.qs_service_order_id=s.id
         )=1
         and exists (
             select 1
             from public.transactions tx
             where tx.qs_service_order_id=s.id
               and tx.order_id=old.id
               and tx.tenant_id=s.tenant_id
               and tx.amount=new.deposit_paid
               and tx.type='income'
               and tx.source='quick_solution'
               and tx.payment_status='completed'
         )
   )
then
    return new;
end if;

-- OPPS106: Do not allow general order editing
-- to bypass canonical payment protection.

if (
    old.source='quick_solution'
    or new.source='quick_solution'
    or exists (
        select 1
        from commerce.service_orders s
        where s.opps_order_id=old.id
    )
)
and (
    new.deposit_paid is distinct from old.deposit_paid
    or new.payment_status is distinct from old.payment_status
    or new.total_amount is distinct from old.total_amount
    or new.tenant_id is distinct from old.tenant_id
    or new.source is distinct from old.source
)
then
    raise exception using
        errcode='42501',
        message='Manage Cafe financial changes through the shared payment service.';
end if;

if public.has_tenant_permission(old.tenant_id,'orders.write') then
    return new;
  end if;

  if public.has_tenant_permission(old.tenant_id,'production.update') then
    v_old := to_jsonb(old)
      - array[
        'status','pipeline_stage',
        'production_method','production_detail_stage',
        'production_client_update','production_internal_note',
        'production_hold_reason',
        'assigned_to','assigned_team','due_date','updated_at'
      ];

    v_new := to_jsonb(new)
      - array[
        'status','pipeline_stage',
        'production_method','production_detail_stage',
        'production_client_update','production_internal_note',
        'production_hold_reason',
        'assigned_to','assigned_team','due_date','updated_at'
      ];

    if v_old is distinct from v_new then
      raise exception using
        errcode='42501',
        message='This workspace role can update production progress only.';
    end if;

    return new;
  end if;

  raise exception using
    errcode='42501',
    message='This workspace role cannot edit orders.';
end
$function$;

-- TEMPORARY FINANCE USER

INSERT INTO auth.users (
    id,aud,role,email,
    raw_app_meta_data,raw_user_meta_data,
    created_at,updated_at
)
VALUES (
    '00000000-0000-4000-8000-000000000099',
    'authenticated','authenticated',
    'opps106-v9gc-test@example.invalid',
    '{}'::jsonb,'{}'::jsonb,
    now(),now()
);

INSERT INTO public.tenant_memberships (
    tenant_id,auth_user_id,tenant_role,status
)
VALUES (
    'a13674aa-0d62-499e-830d-a54079040026',
    '00000000-0000-4000-8000-000000000099',
    'finance','active'
);

SET LOCAL request.jwt.claim.role='service_role';
SET LOCAL request.jwt.claim.sub='';
SET LOCAL request.jwt.claims='{"role":"service_role"}';

-- CREATE OPPS ORDERS

INSERT INTO public.orders (
    id,tenant_id,client_name,order_number,
    source,status,payment_status,
    total_amount,deposit_paid,
    fulfillment_type,payment_environment,
    is_test,excluded_from_reports
)
VALUES
(
    'eeeeeeee-eeee-4eee-8eee-eeeeeeeeee36',
    'a13674aa-0d62-499e-830d-a54079040026',
    'Synthetic V9GC Customer',
    'OPPS106-V9GC-36',
    'quick_solution','confirmed','pending',
    60,0,'collection','live',true,true
),
(
    'eeeeeeee-eeee-4eee-8eee-eeeeeeeeee37',
    'a13674aa-0d62-499e-830d-a54079040026',
    'Synthetic V9GC Customer',
    'OPPS106-V9GC-37',
    'quick_solution','confirmed','pending',
    60,0,'collection','live',true,true
);

-- CREATE LINKED CAFE ORDERS

INSERT INTO commerce.service_orders (
    id,tenant_id,order_number,customer_name,
    channel,status,payment_status,
    subtotal,fulfilment_fee,total_amount,
    fulfilment_type,idempotency_key,
    opps_order_id
)
VALUES
(
    '00000000-0000-4000-8000-000000000036',
    'a13674aa-0d62-499e-830d-a54079040026',
    'OPPS106-V9GC-36',
    'Synthetic V9GC Customer',
    'counter','submitted','unpaid',
    60,0,60,'cafe','OPPS106-V9GC-36',
    'eeeeeeee-eeee-4eee-8eee-eeeeeeeeee36'
),
(
    '00000000-0000-4000-8000-000000000037',
    'a13674aa-0d62-499e-830d-a54079040026',
    'OPPS106-V9GC-37',
    'Synthetic V9GC Customer',
    'counter','submitted','unpaid',
    60,0,60,'cafe','OPPS106-V9GC-37',
    'eeeeeeee-eeee-4eee-8eee-eeeeeeeeee37'
);

-- CREATE APPROVED INVOICES
-- Invoice 37 intentionally has an incorrect total.

INSERT INTO public.opps_invoices (
    id,tenant_id,invoice_number,
    customer_name,source_order_id,
    invoice_date,status,currency_code,
    subtotal,total,amount_paid,balance_due,
    fulfillment_type,public_visible
)
VALUES
(
    'dddddddd-dddd-4ddd-8ddd-dddddddd0036',
    'a13674aa-0d62-499e-830d-a54079040026',
    'OPPS106-V9GC-INV-36',
    'Synthetic V9GC Customer',
    'eeeeeeee-eeee-4eee-8eee-eeeeeeeeee36',
    current_date,'approved','ZAR',
    60,60,0,60,'collection',false
),
(
    'dddddddd-dddd-4ddd-8ddd-dddddddd0037',
    'a13674aa-0d62-499e-830d-a54079040026',
    'OPPS106-V9GC-INV-37',
    'Synthetic V9GC Customer',
    'eeeeeeee-eeee-4eee-8eee-eeeeeeeeee37',
    current_date,'approved','ZAR',
    65,65,0,65,'collection',false
);

SET LOCAL request.jwt.claim.role='authenticated';
SET LOCAL request.jwt.claim.sub='';
SET LOCAL request.jwt.claims='{"role":"authenticated"}';

-- AUTHENTICATED FINANCE SESSION

SET LOCAL SESSION AUTHORIZATION authenticator;
SET LOCAL ROLE authenticated;

SET LOCAL request.jwt.claim.role='authenticated';
SET LOCAL request.jwt.claim.sub=
'00000000-0000-4000-8000-000000000099';

SET LOCAL request.jwt.claims=
'{"role":"authenticated","sub":"00000000-0000-4000-8000-000000000099","email":"opps106-v9gc-test@example.invalid"}';

DO $test$
DECLARE
    p36 uuid := 'eeeeeeee-eeee-4eee-8eee-eeeeeeeeee36';
    p37 uuid := 'eeeeeeee-eeee-4eee-8eee-eeeeeeeeee37';
    k36 uuid := '00000000-0000-4000-8000-000000000936';
    r jsonb;
    first_receipt text;
BEGIN
    IF current_user<>'authenticated'
       OR session_user<>'authenticator'
       OR current_setting(
           'request.jwt.claim.role',true
       ) IS DISTINCT FROM 'authenticated'
       OR (
           current_setting(
               'request.jwt.claims',true
           )::jsonb->>'role'
       ) IS DISTINCT FROM 'authenticated'
    THEN
        RAISE EXCEPTION 'INVALID_FINANCE_CONTEXT';
    END IF;

    r:=public.qs_opps_staff_payment_state(p36);

    IF (r->>'balanceDue')::numeric
       IS DISTINCT FROM 60
       OR r->>'reviewRequired'
       IS DISTINCT FROM 'false'
    THEN
        RAISE EXCEPTION 'INITIAL_STATE_FAILED: %',r;
    END IF;

    RAISE NOTICE 'PASS 1: OPPS initial balance R60';

    r:=public.qs_opps_record_staff_payment(
        p36,'eft',60,'OPPS106-V9GC-EFT',k36
    );

    first_receipt:=r->>'receiptId';

    IF first_receipt IS NULL
       OR r->>'replayed' IS DISTINCT FROM 'false'
    THEN
        RAISE EXCEPTION 'OPPS_EFT_FAILED: %',r;
    END IF;

    RAISE NOTICE 'PASS 2: OPPS EFT recorded';

    r:=public.qs_opps_record_staff_payment(
        p36,'eft',60,'OPPS106-V9GC-EFT',k36
    );

    IF r->>'receiptId' IS DISTINCT FROM first_receipt
       OR r->>'replayed' IS DISTINCT FROM 'true'
    THEN
        RAISE EXCEPTION 'OPPS_REPLAY_FAILED: %',r;
    END IF;

    RAISE NOTICE 'PASS 3: OPPS retry reused receipt';

    r:=public.qs_opps_staff_payment_state(p36);

    IF (r->>'balanceDue')::numeric IS DISTINCT FROM 0
       OR (r->>'cafePaid')::numeric IS DISTINCT FROM 60
       OR (r->>'oppsPaid')::numeric IS DISTINCT FROM 60
       OR (r->>'invoicePaid')::numeric IS DISTINCT FROM 60
       OR r->>'reviewRequired' IS DISTINCT FROM 'false'
    THEN
        RAISE EXCEPTION 'SHARED_BALANCE_FAILED: %',r;
    END IF;

    RAISE NOTICE 'PASS 4: All payment balances agree';

    r:=public.qs_opps_staff_payment_state(p37);

    IF r->>'reviewRequired' IS DISTINCT FROM 'true'
       OR NOT (
           r->'issues' @>
           '["invoice_total_or_currency_mismatch"]'::jsonb
       )
    THEN
        RAISE EXCEPTION 'MISMATCH_NOT_DETECTED: %',r;
    END IF;

    RAISE NOTICE 'PASS 5: Incorrect invoice total detected';

    BEGIN
        r:=public.qs_opps_record_staff_payment(
            p37,'eft',60,'OPPS106-V9GC-INVALID',
            '00000000-0000-4000-8000-000000000937'
        );

        RAISE EXCEPTION 'MISMATCH_PAYMENT_ACCEPTED';

    EXCEPTION WHEN raise_exception THEN
        IF SQLERRM IS DISTINCT FROM
           'Payment records need reconciliation first'
        THEN
            RAISE;
        END IF;

        RAISE NOTICE 'PASS 6: Incorrect invoice blocked payment';
    END;
END
$test$;

RESET ROLE;
RESET SESSION AUTHORIZATION;

-- VERIFY FINANCIAL RECORDS

DO $verify$
DECLARE
    o36 uuid := '00000000-0000-4000-8000-000000000036';
    o37 uuid := '00000000-0000-4000-8000-000000000037';
    p36 uuid := 'eeeeeeee-eeee-4eee-8eee-eeeeeeeeee36';
    p37 uuid := 'eeeeeeee-eeee-4eee-8eee-eeeeeeeeee37';
    i36 uuid := 'dddddddd-dddd-4ddd-8ddd-dddddddd0036';
    i37 uuid := 'dddddddd-dddd-4ddd-8ddd-dddddddd0037';
    receipt uuid;
BEGIN
    IF (
        SELECT count(*) FROM commerce.service_order_payments
        WHERE service_order_id=o36
    )<>1 THEN
        RAISE EXCEPTION 'CANONICAL_RECEIPT_COUNT_FAILED';
    END IF;

    SELECT id INTO receipt
    FROM commerce.service_order_payments
    WHERE service_order_id=o36
      AND provider='eft'
      AND amount=60
      AND status='completed';

    IF receipt IS NULL THEN
        RAISE EXCEPTION 'CANONICAL_RECEIPT_MISSING';
    END IF;

    RAISE NOTICE 'PASS 7: Exactly one canonical receipt';

    IF NOT EXISTS (
        SELECT 1 FROM commerce.service_orders
        WHERE id=o36 AND payment_status='paid'
    ) OR NOT EXISTS (
        SELECT 1 FROM public.orders
        WHERE id=p36 AND payment_status='paid'
          AND deposit_paid=60
    ) THEN
        RAISE EXCEPTION 'ORDER_SYNCHRONIZATION_FAILED';
    END IF;

    RAISE NOTICE 'PASS 8: Cafe and OPPS orders paid';

    IF (
        SELECT count(*) FROM public.invoice_payments
        WHERE invoice_id=i36
    )<>1 OR NOT EXISTS (
        SELECT 1 FROM public.invoice_payments
        WHERE invoice_id=i36
          AND qs_payment_id=receipt
          AND order_id=p36
          AND amount=60
          AND method='eft'
          AND source='order_sync'
          AND reference='OPPS106-V9GC-EFT'
    ) THEN
        RAISE EXCEPTION 'INVOICE_ALLOCATION_FAILED';
    END IF;

    RAISE NOTICE 'PASS 9: Invoice linked to original receipt';

    IF NOT EXISTS (
        SELECT 1 FROM public.opps_invoices
        WHERE id=i36 AND status='paid'
    ) OR public.invoice_amount_paid(i36)
         IS DISTINCT FROM 60::numeric
    THEN
        RAISE EXCEPTION 'INVOICE_PAID_STATUS_FAILED';
    END IF;

    RAISE NOTICE 'PASS 10: Invoice paid R60';

    IF (
        SELECT count(*) FROM public.transactions
        WHERE qs_service_order_id=o36
           OR order_id=p36
    )<>1 OR NOT EXISTS (
        SELECT 1 FROM public.transactions
        WHERE qs_service_order_id=o36
          AND order_id=p36
          AND amount=60
          AND payment_method='eft'
          AND payment_status='completed'
          AND type='income'
          AND source='quick_solution'
    ) THEN
        RAISE EXCEPTION 'FINANCE_DUPLICATION_OR_MISMATCH';
    END IF;

    RAISE NOTICE 'PASS 11: Finance income recorded once';

    IF commerce.qs_invoice_payment_issues(o36)
       IS DISTINCT FROM '[]'::jsonb
    THEN
        RAISE EXCEPTION 'INVOICE_RECONCILIATION_FAILED';
    END IF;

    RAISE NOTICE 'PASS 12: No invoice reconciliation issues';

    IF EXISTS (
        SELECT 1 FROM commerce.service_order_payments
        WHERE service_order_id=o37
    ) OR EXISTS (
        SELECT 1 FROM public.transactions
        WHERE qs_service_order_id=o37 OR order_id=p37
    ) OR EXISTS (
        SELECT 1 FROM public.invoice_payments
        WHERE invoice_id=i37
    ) OR NOT EXISTS (
        SELECT 1 FROM commerce.service_orders
        WHERE id=o37 AND payment_status='unpaid'
    ) OR NOT EXISTS (
        SELECT 1 FROM public.orders
        WHERE id=p37 AND payment_status='pending'
    ) THEN
        RAISE EXCEPTION 'BLOCKED_PAYMENT_CHANGED_RECORDS';
    END IF;

    RAISE NOTICE 'PASS 13: Rejected payment left records unchanged';

    RAISE NOTICE 'OPPS106 V9G-C PASSED';
END
$verify$;

SELECT
    invoice_number,
    status,
    total,
    amount_paid,
    balance_due,
    public.invoice_amount_paid(id) AS actual_receipts
FROM public.opps_invoices
WHERE id IN (
    'dddddddd-dddd-4ddd-8ddd-dddddddd0036',
    'dddddddd-dddd-4ddd-8ddd-dddddddd0037'
)
ORDER BY invoice_number;


DO $security$
DECLARE
    p36 uuid := 'eeeeeeee-eeee-4eee-8eee-eeeeeeeeee36';
    p37 uuid := 'eeeeeeee-eeee-4eee-8eee-eeeeeeeeee37';
    o36 uuid := '00000000-0000-4000-8000-000000000036';
    o37 uuid := '00000000-0000-4000-8000-000000000037';
    u uuid := '00000000-0000-4000-8000-000000000099';
    t uuid := 'a13674aa-0d62-499e-830d-a54079040026';

    original36 jsonb;
    original37 jsonb;
    original_finance jsonb;
    original_cafe37 jsonb;
    test record;
    affected integer;
BEGIN
    IF current_database()<>'opps106_concurrency_v7'
       OR current_user<>'supabase_admin'
       OR auth.uid() IS DISTINCT FROM u
       OR auth.role() IS DISTINCT FROM 'authenticated'
       OR NOT public.has_tenant_permission(
           t,'payments.manage'
       )
       OR public.has_tenant_permission(
           t,'orders.write'
       )
    THEN
        RAISE EXCEPTION 'INVALID_FINANCE_TEST_CONTEXT';
    END IF;

    SELECT to_jsonb(o) INTO original36
    FROM public.orders o WHERE id=p36;

    SELECT to_jsonb(o) INTO original37
    FROM public.orders o WHERE id=p37;

    SELECT to_jsonb(tx) INTO original_finance
    FROM public.transactions tx
    WHERE qs_service_order_id=o36;

    SELECT to_jsonb(s) INTO original_cafe37
    FROM commerce.service_orders s WHERE id=o37;

    IF original36 IS NULL
       OR original37 IS NULL
       OR original_finance IS NULL
       OR original_cafe37 IS NULL
    THEN
        RAISE EXCEPTION 'MISSING_SECURITY_FIXTURES';
    END IF;

    RAISE NOTICE 'PASS D1: Finance context verified';

    -- Repeat the seven previously observed denials.

    FOR test IN
        SELECT * FROM (
            VALUES
            (
                'D2: Fabricated payment',
                format(
                    'UPDATE public.orders SET deposit_paid=60,payment_status=%L WHERE id=%L',
                    'paid',p37
                )
            ),
            (
                'D3: Reduced paid amount',
                format(
                    'UPDATE public.orders SET deposit_paid=30,payment_status=%L WHERE id=%L',
                    'pending',p36
                )
            ),
            (
                'D4: Inflated paid amount',
                format(
                    'UPDATE public.orders SET deposit_paid=120,payment_status=%L WHERE id=%L',
                    'paid',p36
                )
            ),
            (
                'D5: Order price modification',
                format(
                    'UPDATE public.orders SET total_amount=30 WHERE id=%L',
                    p36
                )
            ),
            (
                'D6: Customer modification',
                format(
                    'UPDATE public.orders SET client_name=%L WHERE id=%L',
                    'Unauthorized modification',p36
                )
            ),
            (
                'D7: Mixed financial update',
                format(
                    'UPDATE public.orders SET deposit_paid=60,payment_status=%L,client_name=%L WHERE id=%L',
                    'paid','Unauthorized mixed update',p36
                )
            ),
            (
                'D8: Production transition',
                format(
                    'UPDATE public.orders SET status=%L WHERE id=%L',
                    'in_production',p36
                )
            )
        ) AS cases(label,statement)
    LOOP
        BEGIN
            EXECUTE test.statement;

            RAISE EXCEPTION
                'UNAUTHORIZED_ACTION_ACCEPTED: %',
                test.label;

        EXCEPTION WHEN insufficient_privilege THEN
            RAISE NOTICE 'PASS % blocked',test.label;
        END;
    END LOOP;

    -- D9A: Verify Finance deletion protection.

    BEGIN
        DELETE FROM public.transactions
        WHERE qs_service_order_id=o36;

        RAISE EXCEPTION 'FINANCE_DELETION_ACCEPTED';

    EXCEPTION WHEN insufficient_privilege THEN
        IF SQLERRM IS DISTINCT FROM
           'Manage this receipt through the Cafe payment service.'
        THEN
            RAISE;
        END IF;

        RAISE NOTICE 'PASS D9A: Finance deletion blocked';
    END;

    -- D9B: Verify Finance modification protection.

    BEGIN
        UPDATE public.transactions
        SET amount=120
        WHERE qs_service_order_id=o36;

        RAISE EXCEPTION 'FINANCE_MODIFICATION_ACCEPTED';

    EXCEPTION WHEN insufficient_privilege THEN
        IF SQLERRM IS DISTINCT FROM
           'Manage this receipt through the Cafe payment service.'
        THEN
            RAISE;
        END IF;

        RAISE NOTICE 'PASS D9B: Finance modification blocked';
    END;

    -- D9C: Construct a temporary incomplete projection.
    -- No existing Finance transaction is deleted.
    -- This entire subtransaction is rolled back.

    BEGIN

        IF EXISTS (
            SELECT 1
            FROM commerce.service_order_payments
            WHERE service_order_id=o37
        ) OR EXISTS (
            SELECT 1 FROM public.transactions
            WHERE qs_service_order_id=o37
               OR order_id=p37
        ) THEN
            RAISE EXCEPTION 'INVALID_MISSING_FINANCE_FIXTURE';
        END IF;

        INSERT INTO commerce.service_order_payments (
            tenant_id,
            service_order_id,
            provider,
            status,
            amount,
            recorded_by,
            idempotency_key,
            completed_at,
            staff_reference
        )
        VALUES (
            t,o37,'eft','completed',60,u,
            'OPPS106-V9GD-MISSING-FINANCE',
            now(),
            'OPPS106-V9GD-SYNTHETIC'
        );

        UPDATE commerce.service_orders
        SET payment_status='paid'
        WHERE id=o37 AND tenant_id=t;

        GET DIAGNOSTICS affected = ROW_COUNT;

        IF affected<>1 OR NOT EXISTS (
            SELECT 1
            FROM commerce.service_order_payments
            WHERE service_order_id=o37
              AND tenant_id=t
              AND status='completed'
              AND amount=60
        ) OR EXISTS (
            SELECT 1 FROM public.transactions
            WHERE qs_service_order_id=o37
               OR order_id=p37
        ) THEN
            RAISE EXCEPTION 'INCOMPLETE_PROJECTION_SETUP_FAILED';
        END IF;

        BEGIN
            UPDATE public.orders
            SET deposit_paid=60,payment_status='paid'
            WHERE id=p37;

            RAISE EXCEPTION 'MISSING_FINANCE_ACCEPTED';

        EXCEPTION WHEN insufficient_privilege THEN
            IF SQLERRM IS DISTINCT FROM 'Manage Cafe financial changes through the shared payment service.'
            THEN
                RAISE;
            END IF;

            RAISE NOTICE
                'PASS D9C: Missing Finance projection blocked';
        END;

        -- Roll back the synthetic incomplete payment.

        RAISE EXCEPTION USING
            ERRCODE='ZX001',
            MESSAGE='ROLLBACK_SYNTHETIC_FIXTURE';

    EXCEPTION WHEN SQLSTATE 'ZX001' THEN
        IF SQLERRM IS DISTINCT FROM
           'ROLLBACK_SYNTHETIC_FIXTURE'
        THEN
            RAISE;
        END IF;
    END;

    -- D10: Verify no unauthorized order mutations.

    IF (
        SELECT to_jsonb(o)
        FROM public.orders o WHERE id=p36
    ) IS DISTINCT FROM original36 OR (
        SELECT to_jsonb(o)
        FROM public.orders o WHERE id=p37
    ) IS DISTINCT FROM original37 OR (
        SELECT to_jsonb(s)
        FROM commerce.service_orders s WHERE id=o37
    ) IS DISTINCT FROM original_cafe37 OR EXISTS (
        SELECT 1
        FROM commerce.service_order_payments
        WHERE service_order_id=o37
    ) THEN
        RAISE EXCEPTION 'UNAUTHORIZED_RECORD_MUTATION';
    END IF;

    RAISE NOTICE 'PASS D10: Original records unchanged';

    -- D11: Verify complete Finance record preservation.

    IF (
        SELECT count(*)
        FROM public.transactions
        WHERE qs_service_order_id=o36
    )<>1 OR (
        SELECT to_jsonb(tx)
        FROM public.transactions tx
        WHERE qs_service_order_id=o36
    ) IS DISTINCT FROM original_finance OR EXISTS (
        SELECT 1 FROM public.transactions
        WHERE qs_service_order_id=o37
           OR order_id=p37
    ) THEN
        RAISE EXCEPTION 'FINANCE_INTEGRITY_FAILED';
    END IF;

    RAISE NOTICE 'PASS D11: Canonical Finance record preserved';

    -- D12: Verify invoice reconciliation.

    IF commerce.qs_invoice_payment_issues(o36)
       IS DISTINCT FROM '[]'::jsonb
    THEN
        RAISE EXCEPTION 'RECONCILIATION_CHANGED';
    END IF;

    RAISE NOTICE 'PASS D12: Invoice reconciliation preserved';

    RAISE NOTICE 'OPPS106 V9G-D-R2 PASSED';
END
$security$;


UPDATE public.tenant_memberships
SET tenant_role='counter_staff'
WHERE auth_user_id='00000000-0000-4000-8000-000000000099'
AND tenant_id='a13674aa-0d62-499e-830d-a54079040026';

DO $hardening$
DECLARE
    t uuid := 'a13674aa-0d62-499e-830d-a54079040026';
    u uuid := '00000000-0000-4000-8000-000000000099';
    p36 uuid := 'eeeeeeee-eeee-4eee-8eee-eeeeeeeeee36';
    p37 uuid := 'eeeeeeee-eeee-4eee-8eee-eeeeeeeeee37';
    original36 jsonb;
    original37 jsonb;
    test record;
    affected integer;
BEGIN

    IF current_database()<>'opps106_concurrency_v7'
       OR current_user<>'supabase_admin'
       OR auth.uid() IS DISTINCT FROM u
       OR auth.role() IS DISTINCT FROM 'authenticated'
       OR NOT public.has_tenant_permission(t,'orders.write')
       OR NOT public.has_tenant_permission(t,'payments.manage')
    THEN
        RAISE EXCEPTION 'INVALID_COUNTER_CONTEXT';
    END IF;

    SELECT to_jsonb(o) INTO original36
    FROM public.orders o WHERE id=p36;

    SELECT to_jsonb(o) INTO original37
    FROM public.orders o WHERE id=p37;

    IF original36 IS NULL OR original37 IS NULL THEN
        RAISE EXCEPTION 'MISSING_FIXTURES';
    END IF;

    FOR test IN
        SELECT * FROM (
            VALUES
            (
                'E1: Fabricated payment',
                format(
                    'UPDATE public.orders SET deposit_paid=60,payment_status=%L WHERE id=%L',
                    'paid',p37
                )
            ),
            (
                'E2: Inflated deposit',
                format(
                    'UPDATE public.orders SET deposit_paid=120 WHERE id=%L',
                    p36
                )
            ),
            (
                'E3: Reduced deposit',
                format(
                    'UPDATE public.orders SET deposit_paid=30 WHERE id=%L',
                    p36
                )
            ),
            (
                'E4: Incorrect payment status',
                format(
                    'UPDATE public.orders SET payment_status=%L WHERE id=%L',
                    'pending',p36
                )
            ),
            (
                'E6: Protected order total',
                format(
                    'UPDATE public.orders SET total_amount=120 WHERE id=%L',
                    p36
                )
            ),
            (
                'E7: Protected source',
                format(
                    'UPDATE public.orders SET source=%L WHERE id=%L',
                    'manual',p36
                )
            ),
            (
                'E8: Mixed financial update',
                format(
                    'UPDATE public.orders SET deposit_paid=120,client_name=%L WHERE id=%L',
                    'Unauthorized edit',p36
                )
            )
        ) AS cases(label,statement)
    LOOP
        BEGIN
            EXECUTE test.statement;

            RAISE EXCEPTION
                'UNAUTHORIZED_ACTION_ACCEPTED: %',
                test.label;

        EXCEPTION WHEN insufficient_privilege THEN

            IF SQLERRM IS DISTINCT FROM
               'Manage Cafe financial changes through the shared payment service.'
            THEN
                RAISE;
            END IF;

            RAISE NOTICE 'PASS % blocked',test.label;
        END;
    END LOOP;

    BEGIN
        UPDATE public.orders
        SET client_name='Synthetic permitted edit'
        WHERE id=p36;

        GET DIAGNOSTICS affected = ROW_COUNT;

        IF affected<>1 OR NOT EXISTS (
            SELECT 1 FROM public.orders
            WHERE id=p36
              AND client_name='Synthetic permitted edit'
              AND deposit_paid=60
              AND payment_status='paid'
        ) THEN
            RAISE EXCEPTION 'LEGITIMATE_EDIT_FAILED';
        END IF;

        RAISE NOTICE 'PASS E5: Customer editing preserved';

        RAISE EXCEPTION USING
            ERRCODE='ZX001',
            MESSAGE='ROLLBACK_PERMITTED_EDIT';

    EXCEPTION WHEN SQLSTATE 'ZX001' THEN
        IF SQLERRM IS DISTINCT FROM
           'ROLLBACK_PERMITTED_EDIT'
        THEN
            RAISE;
        END IF;
    END;

    IF (
        SELECT to_jsonb(o)
        FROM public.orders o WHERE id=p36
    ) IS DISTINCT FROM original36 OR (
        SELECT to_jsonb(o)
        FROM public.orders o WHERE id=p37
    ) IS DISTINCT FROM original37
    THEN
        RAISE EXCEPTION 'ORIGINAL_RECORDS_CHANGED';
    END IF;

    RAISE NOTICE 'PASS: Original records preserved';
    RAISE NOTICE 'OPPS106 V9G-E-R4 PASSED';
END
$hardening$;


-- V9G-F-R4: Ordinary OPPS compatibility.

INSERT INTO public.tenant_memberships (
    tenant_id,
    auth_user_id,
    tenant_role,
    status
)
VALUES (
    '6d371f51-274c-4b49-8d59-2aeaf5e89088',
    '00000000-0000-4000-8000-000000000099',
    'admin',
    'active'
);

DO $compatibility$
DECLARE
    t uuid := '6d371f51-274c-4b49-8d59-2aeaf5e89088';
    u uuid := '00000000-0000-4000-8000-000000000099';
    o uuid := 'eeeeeeee-eeee-4eee-8eee-eeeeeeeeee38';
    affected integer;
BEGIN

    IF current_database()<>'opps106_concurrency_v7'
       OR current_user<>'supabase_admin'
       OR auth.uid() IS DISTINCT FROM u
       OR auth.role() IS DISTINCT FROM 'authenticated'
       OR NOT public.is_opps_workspace_tenant(t)
       OR NOT public.has_tenant_permission(t,'orders.write')
    THEN
        RAISE EXCEPTION 'INVALID_COMPATIBILITY_CONTEXT';
    END IF;

    IF EXISTS (
        SELECT 1 FROM public.orders
        WHERE id=o
        OR order_number='OPPS106-V9GF-38'
    ) THEN
        RAISE EXCEPTION 'FIXTURE_COLLISION';
    END IF;

    INSERT INTO public.orders (
        id,
        tenant_id,
        order_number,
        client_name,
        source,
        status,
        priority,
        payment_status,
        total_amount,
        deposit_paid,
        fulfillment_type,
        payment_environment,
        is_test,
        excluded_from_reports
    )
    VALUES (
        o,t,
        'OPPS106-V9GF-38',
        'Synthetic OPPS compatibility',
        'opps',
        'confirmed',
        'normal',
        'pending',
        500,
        0,
        'collection',
        'live',
        true,
        true
    );

    IF EXISTS (
        SELECT 1 FROM commerce.service_orders
        WHERE opps_order_id=o
    ) THEN
        RAISE EXCEPTION 'UNEXPECTED_CAFE_LINK';
    END IF;

    RAISE NOTICE 'PASS F1: Ordinary OPPS fixture created';

    UPDATE public.orders
    SET deposit_paid=150
    WHERE id=o;

    IF NOT EXISTS (
        SELECT 1 FROM public.orders
        WHERE id=o AND deposit_paid=150
        AND payment_status='pending'
    ) THEN
        RAISE EXCEPTION 'INITIAL_DEPOSIT_FAILED';
    END IF;

    RAISE NOTICE 'PASS F2: Initial deposit preserved';

    UPDATE public.orders
    SET deposit_paid=250
    WHERE id=o;

    IF NOT EXISTS (
        SELECT 1 FROM public.orders
        WHERE id=o AND deposit_paid=250
    ) THEN
        RAISE EXCEPTION 'DEPOSIT_UPDATE_FAILED';
    END IF;

    RAISE NOTICE 'PASS F3: Deposit update preserved';

    UPDATE public.orders
    SET total_amount=600
    WHERE id=o;

    IF NOT EXISTS (
        SELECT 1 FROM public.orders
        WHERE id=o AND total_amount=600
        AND deposit_paid=250
    ) THEN
        RAISE EXCEPTION 'PRICE_UPDATE_FAILED';
    END IF;

    RAISE NOTICE 'PASS F4: Ordinary price amendment preserved';

    UPDATE public.orders
    SET deposit_paid=600,
        payment_status='paid'
    WHERE id=o;

    IF NOT EXISTS (
        SELECT 1 FROM public.orders
        WHERE id=o AND deposit_paid=600
        AND payment_status='paid'
    ) THEN
        RAISE EXCEPTION 'FULL_PAYMENT_UPDATE_FAILED';
    END IF;

    RAISE NOTICE 'PASS F5: Ordinary full payment preserved';

    BEGIN
        UPDATE public.orders
        SET source='quick_solution'
        WHERE id=o;

        RAISE EXCEPTION 'UNAUTHORIZED_RECLASSIFICATION_ACCEPTED';

    EXCEPTION WHEN insufficient_privilege THEN

        IF SQLERRM IS DISTINCT FROM
           'Manage Cafe financial changes through the shared payment service.'
        THEN
            RAISE;
        END IF;

        RAISE NOTICE 'PASS F6: Cafe reclassification blocked';
    END;

    IF NOT EXISTS (
        SELECT 1 FROM public.orders
        WHERE id=o
        AND source='opps'
        AND deposit_paid=600
        AND total_amount=600
        AND payment_status='paid'
    ) THEN
        RAISE EXCEPTION 'FINAL_COMPATIBILITY_STATE_INVALID';
    END IF;

    RAISE NOTICE 'PASS F7: Final order state preserved';
    RAISE NOTICE 'OPPS106 V9G-F-R4 PASSED';

END
$compatibility$;

ROLLBACK;