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


DO $guard_e$
BEGIN
    IF md5(pg_get_functiondef(
        'public.qs_opps106_quarantine_verified_qr_capture(uuid,uuid,uuid,bigint,text,text)'::regprocedure
    ))<>'d7c5fde00301b74a99bf80bf9680950f'
    THEN
        RAISE EXCEPTION 'ORIGINAL_DEFINITION_CHANGED';
    END IF;

    IF EXISTS (
        SELECT 1 FROM qr_payments.payment_exceptions
        WHERE gateway_payment_id LIKE 'OPPS106-V10E-%'
    )
    OR EXISTS (
        SELECT 1 FROM qr_payments.unmatched_captures
        WHERE gateway_payment_id LIKE 'OPPS106-V10E-%'
    )
    THEN
        RAISE EXCEPTION 'V10E_FIXTURE_COLLISION';
    END IF;
END
$guard_e$;

CREATE TEMP TABLE v10e_receipts AS
SELECT * FROM commerce.service_order_payments;

CREATE TEMP TABLE v10e_finance AS
SELECT * FROM public.transactions;

CREATE TEMP TABLE v10e_allocations AS
SELECT * FROM public.invoice_payments;

CREATE TEMP TABLE v10e_orders AS
SELECT * FROM commerce.service_orders;

CREATE TEMP TABLE v10e_requests AS
SELECT * FROM qr_payments.payment_requests;

-- OPPS106 V10-E-R4
-- REVIEW ONLY - PRODUCTION NO-GO
-- Local restored database rehearsal candidate.
-- Does not authorize deployment or enable QR issuance.
-- Financial exceptions require trusted backend verification.

CREATE OR REPLACE FUNCTION public.qs_opps106_quarantine_verified_qr_capture(p_request_id uuid, p_order_id uuid, p_tenant_id uuid, p_amount_cents bigint, p_pf_payment_id text, p_reason text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare v qr_payments.payment_requests%rowtype;
  v_order uuid;
  v_ref text:=nullif(btrim(coalesce(p_pf_payment_id,'')),'');
begin
 if coalesce(current_setting('request.jwt.claim.role',true),'')<>'service_role'
    and session_user not in ('postgres','supabase_admin')
 then raise exception using errcode='42501',message='Trusted backend required';end if;
 if p_request_id is null or p_order_id is null or p_tenant_id is null
   or p_amount_cents is null or p_amount_cents<=0
   or v_ref is null or length(v_ref)>180
   or p_reason is null
   or p_reason not in (
       'QR_CHECKOUT_PROVENANCE_REVIEW',
       'GATEWAY_PROVENANCE_MISMATCH',
       'CAPTURE_REQUIRES_RECONCILIATION'
   )
 then return jsonb_build_object('ok',false,'reason','INVALID_IDENTITY');end if;
 -- Match canonical order -> QR lock order used by issuer and settlement.
 select so.id into v_order from commerce.service_orders so
 where so.id=p_order_id and so.tenant_id=p_tenant_id for update;
 select * into v from qr_payments.payment_requests
 where id=p_request_id for update;
 if v_order is null or v.id is null
    or v.target_type<>'cafe_order'
    or v.tenant_id is distinct from p_tenant_id
    or v.target_id is distinct from p_order_id
 then
   insert into qr_payments.unmatched_captures(
     gateway_payment_id,claimed_request_id,claimed_tenant_id,claimed_target_id,
     claimed_type,amount_cents,reason
   ) values(
     v_ref,p_request_id::text,p_tenant_id::text,p_order_id::text,
     'cafe_order',p_amount_cents,'QR_IDENTITY_MISMATCH'
   ) on conflict(gateway_payment_id) do nothing;

    if not found and not exists (
      select 1
      from qr_payments.unmatched_captures u
      where u.gateway_payment_id=v_ref
        and u.amount_cents=p_amount_cents
        and u.claimed_request_id=p_request_id::text
        and u.claimed_tenant_id=p_tenant_id::text
        and u.claimed_target_id=p_order_id::text
        and u.claimed_type='cafe_order'
        and u.reason='QR_IDENTITY_MISMATCH'
    ) then
      return jsonb_build_object(
        'ok',false,
        'status','review_required',
        'reason','CAPTURE_REPLAY_CONFLICT'
      );
    end if;
 else
   insert into qr_payments.payment_exceptions(
     payment_request_id,gateway_payment_id,reason,amount_cents
   ) values(p_request_id,v_ref,p_reason,p_amount_cents)
   on conflict(payment_request_id,gateway_payment_id,reason) do nothing;

    if not found and not exists (
      select 1
      from qr_payments.payment_exceptions e
      where e.payment_request_id=p_request_id
        and e.gateway_payment_id=v_ref
        and e.reason=p_reason
        and e.amount_cents=p_amount_cents
    ) then
      return jsonb_build_object(
        'ok',false,
        'status','review_required',
        'reason','CAPTURE_REPLAY_CONFLICT'
      );
    end if;
 end if;
 return jsonb_build_object('ok',true,'status','review_required');
end $function$;


REVOKE EXECUTE ON FUNCTION
public.qs_opps106_quarantine_verified_qr_capture(
    uuid,uuid,uuid,bigint,text,text
) FROM PUBLIC,anon,authenticated;

GRANT EXECUTE ON FUNCTION
public.qs_opps106_quarantine_verified_qr_capture(
    uuid,uuid,uuid,bigint,text,text
) TO service_role;

DO $permissions$
DECLARE
    f regprocedure :=
        'public.qs_opps106_quarantine_verified_qr_capture(uuid,uuid,uuid,bigint,text,text)'::regprocedure;
BEGIN
    IF has_function_privilege('anon',f,'EXECUTE')
       OR has_function_privilege('authenticated',f,'EXECUTE')
       OR NOT has_function_privilege('service_role',f,'EXECUTE')
    THEN
        RAISE EXCEPTION 'INCORRECT_EXECUTION_PERMISSIONS';
    END IF;

    RAISE NOTICE 'PASS E1: Backend-only execution permissions';
END
$permissions$;

SET LOCAL SESSION AUTHORIZATION authenticator;
SET LOCAL ROLE service_role;

SET LOCAL request.jwt.claim.role='service_role';
SET LOCAL request.jwt.claims='{"role":"service_role"}';

DO $capture$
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

    r := public.qs_opps106_quarantine_verified_qr_capture(
        q,o,t,5900,
        'OPPS106-V10E-UNDER',
        'CAPTURE_REQUIRES_RECONCILIATION'
    );

    IF r->>'ok' IS DISTINCT FROM 'true'
       OR r->>'status' IS DISTINCT FROM 'review_required'
    THEN
        RAISE EXCEPTION 'UNDERPAYMENT_FAILED: %',r;
    END IF;

    RAISE NOTICE 'PASS E2: Matched underpayment accepted';

    r := public.qs_opps106_quarantine_verified_qr_capture(
        q,o,t,6100,
        'OPPS106-V10E-OVER',
        'CAPTURE_REQUIRES_RECONCILIATION'
    );

    IF r->>'ok' IS DISTINCT FROM 'true'
       OR r->>'status' IS DISTINCT FROM 'review_required'
    THEN
        RAISE EXCEPTION 'OVERPAYMENT_FAILED: %',r;
    END IF;

    RAISE NOTICE 'PASS E3: Matched overpayment accepted';

    r := public.qs_opps106_quarantine_verified_qr_capture(
        q,o,t,5900,
        'OPPS106-V10E-UNDER',
        'CAPTURE_REQUIRES_RECONCILIATION'
    );

    IF r->>'ok' IS DISTINCT FROM 'true'
       OR r->>'status' IS DISTINCT FROM 'review_required'
    THEN
        RAISE EXCEPTION 'REPLAY_FAILED: %',r;
    END IF;

    RAISE NOTICE 'PASS E4: Exact replay accepted';

    r := public.qs_opps106_quarantine_verified_qr_capture(
        q,o,t,6000,
        'OPPS106-V10E-NULL',
        NULL
    );

    IF r->>'ok' IS DISTINCT FROM 'false'
       OR r->>'reason' IS DISTINCT FROM 'INVALID_IDENTITY'
    THEN
        RAISE EXCEPTION 'NULL_REASON_NOT_REJECTED: %',r;
    END IF;

    RAISE NOTICE 'PASS E5: Null reason rejected';

    r := public.qs_opps106_quarantine_verified_qr_capture(
        q,o,t,6000,
        'OPPS106-V10E-INVALID',
        'INVALID_TEST_REASON'
    );

    IF r->>'ok' IS DISTINCT FROM 'false'
       OR r->>'reason' IS DISTINCT FROM 'INVALID_IDENTITY'
    THEN
        RAISE EXCEPTION 'INVALID_REASON_NOT_REJECTED: %',r;
    END IF;

    RAISE NOTICE 'PASS E6: Unsupported reason rejected';

    r := public.qs_opps106_quarantine_verified_qr_capture(
        q,o,t,6000,
        'OPPS106-V10E-PROVENANCE',
        'GATEWAY_PROVENANCE_MISMATCH'
    );

    IF r->>'ok' IS DISTINCT FROM 'true'
       OR r->>'status' IS DISTINCT FROM 'review_required'
    THEN
        RAISE EXCEPTION 'PROVENANCE_REGRESSION: %',r;
    END IF;

    RAISE NOTICE 'PASS E7: Existing provenance handling preserved';

    r := public.qs_opps106_quarantine_verified_qr_capture(
        q,o,t,5800,
        'OPPS106-V10E-UNDER',
        'CAPTURE_REQUIRES_RECONCILIATION'
    );

    IF r->>'ok' IS DISTINCT FROM 'false'
   OR r->>'reason' IS DISTINCT FROM 'CAPTURE_REPLAY_CONFLICT'
THEN
    RAISE EXCEPTION 'CHANGED_AMOUNT_REPLAY_NOT_REJECTED: %',r;
END IF;

RAISE NOTICE 'PASS E15: Matched conflicting amount replay rejected';

END
$capture$;

RESET ROLE;
RESET SESSION AUTHORIZATION;

DO $integrity$
BEGIN

    IF (
        SELECT count(*)
        FROM qr_payments.payment_exceptions
        WHERE gateway_payment_id LIKE 'OPPS106-V10E-%'
    )<>3 THEN
        RAISE EXCEPTION 'INCORRECT_EXCEPTION_COUNT';
    END IF;

    RAISE NOTICE 'PASS E8: Exactly three unique exceptions';

    IF NOT EXISTS (
        SELECT 1 FROM qr_payments.payment_exceptions
        WHERE gateway_payment_id='OPPS106-V10E-UNDER'
          AND payment_request_id=
              '00000000-0000-4000-8000-000000000941'
          AND reason='CAPTURE_REQUIRES_RECONCILIATION'
          AND amount_cents=5900
    )
    OR NOT EXISTS (
        SELECT 1 FROM qr_payments.payment_exceptions
        WHERE gateway_payment_id='OPPS106-V10E-OVER'
          AND payment_request_id=
              '00000000-0000-4000-8000-000000000941'
          AND reason='CAPTURE_REQUIRES_RECONCILIATION'
          AND amount_cents=6100
    )
    THEN
        RAISE EXCEPTION 'AMOUNT_EVIDENCE_CHANGED';
    END IF;

    RAISE NOTICE 'PASS E9: Original financial evidence preserved';

    IF EXISTS (
        SELECT 1 FROM qr_payments.unmatched_captures
        WHERE gateway_payment_id LIKE 'OPPS106-V10E-%'
    ) THEN
        RAISE EXCEPTION 'INCORRECT_UNMATCHED_ROUTING';
    END IF;

    RAISE NOTICE 'PASS E10: Matched exception routing verified';

    IF EXISTS (
        SELECT * FROM commerce.service_order_payments
        EXCEPT ALL
        SELECT * FROM v10e_receipts
    )
    OR EXISTS (
        SELECT * FROM v10e_receipts
        EXCEPT ALL
        SELECT * FROM commerce.service_order_payments
    )
    THEN
        RAISE EXCEPTION 'RECEIPT_CONTENT_CHANGED';
    END IF;

    RAISE NOTICE 'PASS E11: Complete receipt ledger unchanged';

    IF EXISTS (
        SELECT * FROM public.transactions
        EXCEPT ALL
        SELECT * FROM v10e_finance
    )
    OR EXISTS (
        SELECT * FROM v10e_finance
        EXCEPT ALL
        SELECT * FROM public.transactions
    )
    THEN
        RAISE EXCEPTION 'FINANCE_CONTENT_CHANGED';
    END IF;

    RAISE NOTICE 'PASS E12: Complete Finance ledger unchanged';

    IF EXISTS (
        SELECT * FROM public.invoice_payments
        EXCEPT ALL
        SELECT * FROM v10e_allocations
    )
    OR EXISTS (
        SELECT * FROM v10e_allocations
        EXCEPT ALL
        SELECT * FROM public.invoice_payments
    )
    THEN
        RAISE EXCEPTION 'ALLOCATION_CONTENT_CHANGED';
    END IF;

    RAISE NOTICE 'PASS E13: Complete invoice allocations unchanged';

    IF EXISTS (
        SELECT * FROM commerce.service_orders
        EXCEPT ALL
        SELECT * FROM v10e_orders
    )
    OR EXISTS (
        SELECT * FROM v10e_orders
        EXCEPT ALL
        SELECT * FROM commerce.service_orders
    )
    OR EXISTS (
        SELECT * FROM qr_payments.payment_requests
        EXCEPT ALL
        SELECT * FROM v10e_requests
    )
    OR EXISTS (
        SELECT * FROM v10e_requests
        EXCEPT ALL
        SELECT * FROM qr_payments.payment_requests
    )
    THEN
        RAISE EXCEPTION 'ORDER_OR_REQUEST_CONTENT_CHANGED';
    END IF;

    RAISE NOTICE 'PASS E14: Complete order and QR states preserved';

    RAISE NOTICE 'OPPS106 V10-E-R5 PASSED';

END
$integrity$;

SELECT gateway_payment_id,amount_cents,reason
FROM qr_payments.payment_exceptions
WHERE gateway_payment_id LIKE 'OPPS106-V10E-%'
ORDER BY gateway_payment_id;


SET LOCAL SESSION AUTHORIZATION authenticator;
SET LOCAL ROLE service_role;

SET LOCAL request.jwt.claim.role='service_role';
SET LOCAL request.jwt.claims='{"role":"service_role"}';

DO $unmatched_replay$
DECLARE
    r jsonb;
    q uuid := '00000000-0000-4000-8000-000000000992';
    o uuid := '00000000-0000-4000-8000-000000000991';
    t uuid := 'a13674aa-0d62-499e-830d-a54079040026';
BEGIN

    r := public.qs_opps106_quarantine_verified_qr_capture(
        q,o,t,6000,
        'OPPS106-V10E-R6-UNKNOWN',
        'GATEWAY_PROVENANCE_MISMATCH'
    );

    IF r->>'ok' IS DISTINCT FROM 'true'
       OR r->>'status' IS DISTINCT FROM 'review_required'
    THEN
        RAISE EXCEPTION 'UNMATCHED_CAPTURE_FAILED: %',r;
    END IF;

    RAISE NOTICE 'PASS E16: Original unmatched capture accepted';

    r := public.qs_opps106_quarantine_verified_qr_capture(
        q,o,t,6000,
        'OPPS106-V10E-R6-UNKNOWN',
        'GATEWAY_PROVENANCE_MISMATCH'
    );

    IF r->>'ok' IS DISTINCT FROM 'true'
       OR r->>'status' IS DISTINCT FROM 'review_required'
    THEN
        RAISE EXCEPTION 'UNMATCHED_EXACT_REPLAY_FAILED: %',r;
    END IF;

    RAISE NOTICE 'PASS E17: Exact unmatched replay accepted';

    r := public.qs_opps106_quarantine_verified_qr_capture(
        q,o,t,6100,
        'OPPS106-V10E-R6-UNKNOWN',
        'GATEWAY_PROVENANCE_MISMATCH'
    );

    IF r->>'ok' IS DISTINCT FROM 'false'
       OR r->>'reason' IS DISTINCT FROM 'CAPTURE_REPLAY_CONFLICT'
    THEN
        RAISE EXCEPTION 'UNMATCHED_AMOUNT_CONFLICT_IGNORED: %',r;
    END IF;

    RAISE NOTICE 'PASS E18: Unmatched conflicting amount rejected';

    r := public.qs_opps106_quarantine_verified_qr_capture(
        q,
        '00000000-0000-4000-8000-000000000993',
        t,6000,
        'OPPS106-V10E-R6-UNKNOWN',
        'GATEWAY_PROVENANCE_MISMATCH'
    );

    IF r->>'ok' IS DISTINCT FROM 'false'
       OR r->>'reason' IS DISTINCT FROM 'CAPTURE_REPLAY_CONFLICT'
    THEN
        RAISE EXCEPTION 'UNMATCHED_IDENTITY_CONFLICT_IGNORED: %',r;
    END IF;

    RAISE NOTICE 'PASS E19: Changed order identity rejected';

END
$unmatched_replay$;

RESET ROLE;
RESET SESSION AUTHORIZATION;

DO $final_integrity$
BEGIN
    IF (
        SELECT count(*)
        FROM qr_payments.unmatched_captures
        WHERE gateway_payment_id='OPPS106-V10E-R6-UNKNOWN'
    )<>1
    OR NOT EXISTS (
        SELECT 1
        FROM qr_payments.unmatched_captures
        WHERE gateway_payment_id='OPPS106-V10E-R6-UNKNOWN'
          AND amount_cents=6000
          AND claimed_request_id=
              '00000000-0000-4000-8000-000000000992'
          AND claimed_target_id=
              '00000000-0000-4000-8000-000000000991'
          AND claimed_tenant_id=
              'a13674aa-0d62-499e-830d-a54079040026'
    )
    THEN
        RAISE EXCEPTION 'ORIGINAL_UNMATCHED_EVIDENCE_CHANGED';
    END IF;

    RAISE NOTICE 'PASS E20: Original unmatched evidence preserved';

    IF EXISTS (
        SELECT * FROM commerce.service_order_payments
        EXCEPT ALL SELECT * FROM v10e_receipts
    )
    OR EXISTS (
        SELECT * FROM v10e_receipts
        EXCEPT ALL SELECT * FROM commerce.service_order_payments
    )
    OR EXISTS (
        SELECT * FROM public.transactions
        EXCEPT ALL SELECT * FROM v10e_finance
    )
    OR EXISTS (
        SELECT * FROM v10e_finance
        EXCEPT ALL SELECT * FROM public.transactions
    )
    OR EXISTS (
        SELECT * FROM public.invoice_payments
        EXCEPT ALL SELECT * FROM v10e_allocations
    )
    OR EXISTS (
        SELECT * FROM v10e_allocations
        EXCEPT ALL SELECT * FROM public.invoice_payments
    )
    OR EXISTS (
        SELECT * FROM commerce.service_orders
        EXCEPT ALL SELECT * FROM v10e_orders
    )
    OR EXISTS (
        SELECT * FROM v10e_orders
        EXCEPT ALL SELECT * FROM commerce.service_orders
    )
    OR EXISTS (
        SELECT * FROM qr_payments.payment_requests
        EXCEPT ALL SELECT * FROM v10e_requests
    )
    OR EXISTS (
        SELECT * FROM v10e_requests
        EXCEPT ALL SELECT * FROM qr_payments.payment_requests
    )
    THEN
        RAISE EXCEPTION 'FINANCIAL_STATE_CHANGED';
    END IF;

    RAISE NOTICE 'PASS E21: Financial and order integrity preserved';
    RAISE NOTICE 'OPPS106 V10-E-R6 PASSED';

END
$final_integrity$;

ROLLBACK;