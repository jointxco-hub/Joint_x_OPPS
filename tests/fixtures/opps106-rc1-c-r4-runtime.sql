BEGIN;

SET LOCAL statement_timeout='30s';
SET LOCAL lock_timeout='5s';

DO $safety$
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
       OR EXISTS (
           SELECT 1 FROM qr_payments.unmatched_captures
           WHERE gateway_payment_id LIKE 'OPPS106-RC1-%'
       )
    THEN
        RAISE EXCEPTION 'UNSAFE_REHEARSAL_ENVIRONMENT';
    END IF;

    RAISE NOTICE 'PASS: Offline safety checks';
END
$safety$;

CREATE TEMP TABLE rc1_receipts AS
SELECT * FROM commerce.service_order_payments;

CREATE TEMP TABLE rc1_finance AS
SELECT * FROM public.transactions;

CREATE TEMP TABLE rc1_allocations AS
SELECT * FROM public.invoice_payments;

CREATE TEMP TABLE rc1_orders AS
SELECT * FROM public.orders;

CREATE TEMP TABLE rc1_service_orders AS
SELECT * FROM commerce.service_orders;

CREATE TEMP TABLE rc1_invoices AS
SELECT * FROM public.opps_invoices;

CREATE TEMP TABLE rc1_requests AS
SELECT * FROM qr_payments.payment_requests;
-- OPPS106 RC1-B
-- REVIEW ONLY - PRODUCTION NO-GO
-- Consolidated Cafe security and backend authorization.
-- Requires combined runtime and caller compatibility verification.
-- No live gateway enablement.
-- Not a deployment migration.

-- OPPS106 RC1-A
-- REVIEW ONLY - PRODUCTION NO-GO
-- Consolidated previously rehearsed security functions.
-- Source checkpoint: 51681a56d1fd4202aa9358a2912dc818cd4346ac
-- No gateway enablement.
-- Not a deployment migration.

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


CREATE OR REPLACE FUNCTION public.apply_invoice_payfast_payment(p_invoice_id uuid, p_amount numeric, p_pf_payment_id text, p_raw_itn jsonb DEFAULT '{}'::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'public'
AS $function$
declare
  v_invoice          public.opps_invoices%rowtype;
  v_cafe_order_id uuid;
  v_amount           numeric(14,2);
  v_ref              text := nullif(btrim(p_pf_payment_id), '');
  v_existing_id      uuid;
  v_row_id           uuid;
  v_balance          numeric(14,2);
  v_status_before    text;
  v_status_after     text;
  v_new_status       text;
  v_effective_status text;
begin
  if coalesce(auth.role(),'')<>'service_role'
     and session_user not in ('postgres','supabase_admin')
  then
    raise exception using
      errcode='42501',
      message='Trusted backend access is required.';
  end if;

  -- Resolve before the legacy invoice lock to avoid inverse lock order.
  select o.id into v_cafe_order_id from commerce.service_orders o join public.opps_invoices i
    on i.source_order_id=o.opps_order_id and i.tenant_id=o.tenant_id where i.id=p_invoice_id;
  if v_cafe_order_id is not null then
    return commerce.qs_apply_invoice_payfast_payment(p_invoice_id,v_cafe_order_id,p_amount,p_pf_payment_id,p_raw_itn);
  end if;
  if v_ref is null then
    -- A COMPLETE ITN with no pf_payment_id cannot be deduplicated safely —
    -- refuse rather than risk folding it twice or never telling a
    -- legitimate retry apart from a fresh payment.
    return jsonb_build_object('ok', false, 'reason', 'PF_PAYMENT_ID_REQUIRED');
  end if;
  if p_amount is null or p_amount <= 0 then
    return jsonb_build_object('ok', false, 'reason', 'AMOUNT_INVALID');
  end if;
  v_amount := round(p_amount, 2);

  -- ── lock: see ATOMICITY note in 20260913110000. ─────────────────────
  select * into v_invoice from public.opps_invoices where id = p_invoice_id for update;
  if not found then
    return jsonb_build_object('ok', false, 'reason', 'INVOICE_NOT_FOUND');
  end if;
  if v_invoice.status = 'void' then
    return jsonb_build_object('ok', false, 'reason', 'INVOICE_VOID');
  end if;

  -- ── idempotent replay: same (invoice, pf_payment_id) -> original result,
  --    no second payment, no second activity row. PayFast's own ITN can
  --    and does retry.
  select id into v_existing_id
  from public.invoice_payments
  where invoice_id = p_invoice_id and source = 'payfast' and reference = v_ref
  limit 1;
  if v_existing_id is not null then
    return jsonb_build_object(
      'ok', true, 'replayed', true, 'payment_id', v_existing_id,
      'amount_paid', public.invoice_amount_paid(p_invoice_id),
      'balance_due', public.invoice_balance_due(p_invoice_id),
      'payment_status', public.invoice_payment_status(p_invoice_id)
    );
  end if;

  -- ── already fully settled: never fold in a second, genuinely-distinct
  --    completed PayFast session against an invoice with nothing left
  --    owing (two tabs, a very late notification, a manual payment
  --    recorded meanwhile, ...). Diagnosed separately from the
  --    overpayment case below because it is a calmer, more specific
  --    situation for reconciliation to read. ──────────────────────────
  v_balance       := public.invoice_balance_due(p_invoice_id);
  v_status_before := public.invoice_payment_status(p_invoice_id);
  if v_status_before = 'paid' or v_balance <= 0 then
    return jsonb_build_object(
      'ok', true, 'ignored', true, 'reason', 'INVOICE_ALREADY_PAID',
      'amount_paid', public.invoice_amount_paid(p_invoice_id),
      'balance_due', v_balance, 'payment_status', v_status_before
    );
  end if;

  -- ── OVERPAYMENT POLICY: reject/quarantine, do not record, do not
  --    clamp. See 20260913110000's header comment for the full
  --    reasoning. ───────────────────────────────────────────────────
  if v_amount > v_balance + 0.02 then
    -- Narrow, safe dedupe: PayFast (or a manual replay) resubmitting the
    -- SAME rejected pf_payment_id must not pile up a fresh identical
    -- activity row on every retry. Concurrency safety comes from the
    -- invoice FOR UPDATE lock already held above (this whole function
    -- runs under it) — no new unique index or second ledger table is
    -- needed for that. Deliberately does NOT touch accepted-payment
    -- idempotency, which is a separate, already-indexed path
    -- (invoice_payments_payfast_ref_once).
    if not exists (
      select 1 from public.opps_invoice_activity
      where invoice_id = p_invoice_id
        and activity_type = 'invoice_payment_rejected'
        and metadata->>'reference' = v_ref
        and metadata->>'reason' = 'INVOICE_PAYMENT_OVERPAYMENT_REJECTED'
    ) then
      -- No raw_itn / signature stored here — attempted amount, the balance
      -- at decision time, and the PayFast reference are all reconciliation
      -- needs; the ITN's own signature has already served its one purpose
      -- (validated at the edge-function layer before this RPC is ever
      -- called) and has no further use once durably logged.
      insert into public.opps_invoice_activity (
        invoice_id, tenant_id, activity_type, activity_label, activity_note,
        from_status, to_status, metadata, created_by
      ) values (
        p_invoice_id, v_invoice.tenant_id,
        'invoice_payment_rejected', 'PayFast payment rejected — exceeds balance',
        format('payfast %s exceeds outstanding balance %s · pf_payment_id %s',
               to_char(v_amount, 'FM999999999990.00'), to_char(v_balance, 'FM999999999990.00'), v_ref),
        v_invoice.status, v_invoice.status,
        jsonb_strip_nulls(jsonb_build_object(
          'reason',          'INVOICE_PAYMENT_OVERPAYMENT_REJECTED',
          'amount_received', v_amount,
          'balance_due',     v_balance,
          'reference',       v_ref
        )),
        null
      );
    end if;
    return jsonb_build_object(
      'ok', false, 'reason', 'INVOICE_PAYMENT_OVERPAYMENT_REJECTED',
      'expected_max', v_balance, 'received', v_amount
    );
  end if;

  -- Metadata is a small allowlist, never the raw ITN. `signature` (and
  -- everything else PayFast sends) is dropped here regardless of what the
  -- caller passes as p_raw_itn — the same "no raw_itn / signature stored"
  -- guarantee the rejected-overpayment path above already gives, now
  -- applied to the accepted path too. Only fields with standalone
  -- reconciliation value and no existing canonical column are kept:
  -- amount/pf_payment_id/invoice_id already have their own columns above,
  -- so payment_status, item_name and m_payment_id are redundant with them
  -- and are deliberately left out; amount_fee/amount_net are PayFast's own
  -- fee breakdown and are not captured anywhere else in this schema.
  -- ── valid amount (exact, or a genuine partial ≤ balance): record it ──
  insert into public.invoice_payments (
    tenant_id, invoice_id, amount, paid_at, method, reference, source, order_id, created_by, metadata
  ) values (
    v_invoice.tenant_id, p_invoice_id, v_amount, now(), 'payfast', v_ref, 'payfast',
    v_invoice.source_order_id, null,
    jsonb_strip_nulls(jsonb_build_object(
      'recorded_via', 'apply_invoice_payfast_payment',
      'payfast_amount_fee', nullif(p_raw_itn->>'amount_fee', '')::numeric,
      'payfast_amount_net', nullif(p_raw_itn->>'amount_net', '')::numeric
    ))
  )
  on conflict (invoice_id, reference) where source = 'payfast' and reference is not null
    do nothing
  returning id into v_row_id;

  -- lost a race to a concurrent identical ITN retry -> treat as replay,
  -- not a second payment / second activity row.
  if v_row_id is null then
    select id into v_row_id
    from public.invoice_payments
    where invoice_id = p_invoice_id and source = 'payfast' and reference = v_ref
    limit 1;
    return jsonb_build_object(
      'ok', true, 'replayed', true, 'payment_id', v_row_id,
      'amount_paid', public.invoice_amount_paid(p_invoice_id),
      'balance_due', public.invoice_balance_due(p_invoice_id),
      'payment_status', public.invoice_payment_status(p_invoice_id)
    );
  end if;

  -- trg_invoice_payments_refresh_cache has now recomputed
  -- opps_invoices.amount_paid / balance_due from the ledger.

  -- ── compat status mirror — identical safe-transition rules to
  --    record_manual_invoice_payment (never overwrites draft / void /
  --    exported / imported_to_zoho).
  v_status_after     := public.invoice_payment_status(p_invoice_id);
  v_effective_status := v_invoice.status;
  if v_invoice.status in ('approved', 'partially_paid') then
    v_new_status := case v_status_after
                      when 'paid'    then 'paid'
                      when 'partial' then 'partially_paid'
                      else null
                    end;
  elsif v_invoice.status = 'overdue' and v_status_after = 'paid' then
    v_new_status := 'paid';
  end if;
  if v_new_status is not null and v_new_status is distinct from v_invoice.status then
    update public.opps_invoices set status = v_new_status where id = p_invoice_id;
    v_effective_status := v_new_status;
  end if;

  -- ── canonical payment audit event (same transaction) ────────────
  -- created_by is NULL: this is a customer-initiated, webhook-reconciled
  -- payment, not a staff action.
  insert into public.opps_invoice_activity (
    invoice_id, tenant_id, activity_type, activity_label, activity_note,
    from_status, to_status, metadata, created_by
  ) values (
    p_invoice_id, v_invoice.tenant_id,
    'invoice_payment_recorded', 'Payment recorded',
    format('payfast %s · pf_payment_id %s', to_char(v_amount, 'FM999999999990.00'), v_ref),
    v_invoice.status, v_effective_status,
    jsonb_strip_nulls(jsonb_build_object(
      'payment_id',     v_row_id,
      'amount',         v_amount,
      'source',         'payfast',
      'method',         'payfast',
      'reference',      v_ref,
      'payment_status', v_status_after,
      'amount_paid',    public.invoice_amount_paid(p_invoice_id),
      'balance_due',    public.invoice_balance_due(p_invoice_id)
    )),
    null
  );

  return jsonb_build_object(
    'ok', true, 'replayed', false, 'payment_id', v_row_id,
    'amount_paid', public.invoice_amount_paid(p_invoice_id),
    'balance_due', public.invoice_balance_due(p_invoice_id),
    'payment_status', v_status_after
  );
end;
$function$;


REVOKE EXECUTE ON FUNCTION public.apply_invoice_payfast_payment(uuid,numeric,text,jsonb) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.apply_invoice_payfast_payment(uuid,numeric,text,jsonb) TO service_role;

REVOKE EXECUTE ON FUNCTION public.qs_apply_quick_solution_payment(uuid,numeric,text,jsonb) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.qs_apply_quick_solution_payment(uuid,numeric,text,jsonb) TO service_role;

REVOKE EXECUTE ON FUNCTION public.qs_opps106_quarantine_verified_qr_capture(uuid,uuid,uuid,bigint,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.qs_opps106_quarantine_verified_qr_capture(uuid,uuid,uuid,bigint,text,text) TO service_role;

REVOKE EXECUTE ON FUNCTION public.qs_opps106_settle_counter_qr_live_candidate(uuid,uuid,uuid,bigint,text,jsonb) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.qs_opps106_settle_counter_qr_live_candidate(uuid,uuid,uuid,bigint,text,jsonb) TO service_role;

REVOKE EXECUTE ON FUNCTION public.qs_opps106_get_counter_qr_checkout_identity(uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.qs_opps106_get_counter_qr_checkout_identity(uuid) TO service_role;

REVOKE EXECUTE ON FUNCTION public.qs_opps106_record_counter_qr_noncomplete_live_candidate(uuid,uuid,uuid,bigint,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.qs_opps106_record_counter_qr_noncomplete_live_candidate(uuid,uuid,uuid,bigint,text,text) TO service_role;


DO $permissions$
DECLARE
    sig text;
BEGIN
    FOREACH sig IN ARRAY ARRAY[
        'public.apply_invoice_payfast_payment(uuid,numeric,text,jsonb)',
        'public.qs_apply_quick_solution_payment(uuid,numeric,text,jsonb)',
        'public.qs_opps106_quarantine_verified_qr_capture(uuid,uuid,uuid,bigint,text,text)',
        'public.qs_opps106_settle_counter_qr_live_candidate(uuid,uuid,uuid,bigint,text,jsonb)',
        'public.qs_opps106_get_counter_qr_checkout_identity(uuid)',
        'public.qs_opps106_record_counter_qr_noncomplete_live_candidate(uuid,uuid,uuid,bigint,text,text)'
    ]
    LOOP
        IF has_function_privilege('anon',sig,'EXECUTE')
           OR has_function_privilege('authenticated',sig,'EXECUTE')
           OR NOT has_function_privilege('service_role',sig,'EXECUTE')
        THEN
            RAISE EXCEPTION 'UNSAFE_PERMISSIONS: %',sig;
        END IF;

        RAISE NOTICE 'PASS: Backend-only permissions: %',sig;
    END LOOP;
END
$permissions$;

SET LOCAL SESSION AUTHORIZATION authenticator;
SET LOCAL ROLE anon;
SET LOCAL request.jwt.claim.role='anon';
SET LOCAL request.jwt.claims='{"role":"anon"}';

DO $anon$
BEGIN
    BEGIN
        PERFORM public.apply_invoice_payfast_payment(
            '00000000-0000-4000-8000-000000000999',
            60,'OPPS106-RC1-ANON','{}'::jsonb
        );

        RAISE EXCEPTION 'ANON_SETTLEMENT_NOT_BLOCKED';

    EXCEPTION WHEN insufficient_privilege THEN
        RAISE NOTICE 'PASS: Anonymous invoice settlement blocked';
    END;
END
$anon$;

RESET ROLE;
RESET SESSION AUTHORIZATION;

SET LOCAL SESSION AUTHORIZATION authenticator;
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claim.role='authenticated';
SET LOCAL request.jwt.claim.sub=
    '00000000-0000-4000-8000-000000000099';
SET LOCAL request.jwt.claims=
    '{"role":"authenticated","sub":"00000000-0000-4000-8000-000000000099"}';

DO $authenticated$
BEGIN
    BEGIN
        PERFORM public.apply_invoice_payfast_payment(
            '00000000-0000-4000-8000-000000000999',
            60,'OPPS106-RC1-AUTH','{}'::jsonb
        );

        RAISE EXCEPTION 'AUTH_SETTLEMENT_NOT_BLOCKED';

    EXCEPTION WHEN insufficient_privilege THEN
        RAISE NOTICE 'PASS: Authenticated invoice settlement blocked';
    END;

    BEGIN
        PERFORM public.qs_opps106_quarantine_verified_qr_capture(
            '00000000-0000-4000-8000-000000000992',
            '00000000-0000-4000-8000-000000000991',
            'a13674aa-0d62-499e-830d-a54079040026',
            6000,'OPPS106-RC1-AUTH',
            'CAPTURE_REQUIRES_RECONCILIATION'
        );

        RAISE EXCEPTION 'AUTH_QUARANTINE_NOT_BLOCKED';

    EXCEPTION WHEN insufficient_privilege THEN
        RAISE NOTICE 'PASS: Unauthorized capture registration blocked';
    END;
END
$authenticated$;

RESET ROLE;
RESET SESSION AUTHORIZATION;

SET LOCAL SESSION AUTHORIZATION authenticator;
SET LOCAL ROLE service_role;
SET LOCAL request.jwt.claim.role='service_role';
SET LOCAL request.jwt.claim.sub='';
SET LOCAL request.jwt.claims='{"role":"service_role"}';

DO $backend$
DECLARE
    r jsonb;
BEGIN
    r := public.apply_invoice_payfast_payment(
        '00000000-0000-4000-8000-000000000999',
        60,'OPPS106-RC1-BACKEND','{}'::jsonb
    );

    IF r->>'reason' IS DISTINCT FROM 'INVOICE_NOT_FOUND'
    THEN
        RAISE EXCEPTION 'BACKEND_INVOICE_CALL_FAILED: %',r;
    END IF;

    RAISE NOTICE 'PASS: Trusted backend invoice execution';

    r := public.qs_apply_quick_solution_payment(
        '00000000-0000-4000-8000-000000000032',
        60,'OPPS106-CONFLICT-PF-32-A','{}'::jsonb
    );

    IF r->>'ok' IS DISTINCT FROM 'true'
       OR r->>'duplicate' IS DISTINCT FROM 'true'
    THEN
        RAISE EXCEPTION 'CANONICAL_REPLAY_FAILED: %',r;
    END IF;

    RAISE NOTICE 'PASS: Existing Cafe receipt replay preserved';

    r := public.qs_opps106_quarantine_verified_qr_capture(
        '00000000-0000-4000-8000-000000000992',
        '00000000-0000-4000-8000-000000000991',
        'a13674aa-0d62-499e-830d-a54079040026',
        6000,'OPPS106-RC1-CAPTURE',
        'CAPTURE_REQUIRES_RECONCILIATION'
    );

    IF r->>'ok' IS DISTINCT FROM 'true'
       OR r->>'status' IS DISTINCT FROM 'review_required'
    THEN
        RAISE EXCEPTION 'QUARANTINE_FAILED: %',r;
    END IF;

    RAISE NOTICE 'PASS: Trusted capture quarantine';

    r := public.qs_opps106_quarantine_verified_qr_capture(
        '00000000-0000-4000-8000-000000000992',
        '00000000-0000-4000-8000-000000000991',
        'a13674aa-0d62-499e-830d-a54079040026',
        6100,'OPPS106-RC1-CAPTURE',
        'CAPTURE_REQUIRES_RECONCILIATION'
    );

    IF r->>'ok' IS DISTINCT FROM 'false'
       OR r->>'reason' IS DISTINCT FROM 'CAPTURE_REPLAY_CONFLICT'
    THEN
        RAISE EXCEPTION 'CONFLICTING_REPLAY_FAILED: %',r;
    END IF;

    RAISE NOTICE 'PASS: Conflicting capture replay rejected';
END
$backend$;

RESET ROLE;
RESET SESSION AUTHORIZATION;

DO $integrity$
DECLARE
    pair record;
    changed boolean;
BEGIN
    FOR pair IN
        SELECT * FROM (
            VALUES
            ('commerce.service_order_payments','rc1_receipts'),
            ('public.transactions','rc1_finance'),
            ('public.invoice_payments','rc1_allocations'),
            ('public.orders','rc1_orders'),
            ('commerce.service_orders','rc1_service_orders'),
            ('public.opps_invoices','rc1_invoices'),
            ('qr_payments.payment_requests','rc1_requests')
        ) AS v(live_table,snapshot_table)
    LOOP
        EXECUTE format(
            'SELECT EXISTS (
                SELECT to_jsonb(t) FROM %s t
                EXCEPT ALL
                SELECT to_jsonb(s) FROM %I s
            ) OR EXISTS (
                SELECT to_jsonb(s) FROM %I s
                EXCEPT ALL
                SELECT to_jsonb(t) FROM %s t
            )',
            pair.live_table,
            pair.snapshot_table,
            pair.snapshot_table,
            pair.live_table
        ) INTO changed;

        IF changed THEN
            RAISE EXCEPTION 'FINANCIAL_STATE_CHANGED: %',
                pair.live_table;
        END IF;

        RAISE NOTICE 'PASS: Complete table unchanged: %',
            pair.live_table;
    END LOOP;

    IF (
        SELECT count(*)
        FROM qr_payments.unmatched_captures
        WHERE gateway_payment_id='OPPS106-RC1-CAPTURE'
    )<>1
    OR NOT EXISTS (
        SELECT 1
        FROM qr_payments.unmatched_captures
        WHERE gateway_payment_id='OPPS106-RC1-CAPTURE'
          AND amount_cents=6000
    )
    THEN
        RAISE EXCEPTION 'ORIGINAL_CAPTURE_CHANGED';
    END IF;

    RAISE NOTICE 'PASS: Original capture evidence preserved';
    RAISE NOTICE 'OPPS106 RC1-C-R4 PASSED';
END
$integrity$;

ROLLBACK;