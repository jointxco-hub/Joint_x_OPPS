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
$function$
