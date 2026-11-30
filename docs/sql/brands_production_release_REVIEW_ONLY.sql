-- REVIEW ONLY: apply after customer allocation in a staging rollback transaction.
-- Blank-only internal release into OPPS preflight. No stock consumption, payment projection or dispatch.
create table brands_private.rehearsal_production_releases(
 order_id uuid primary key references public.orders(id), request_id uuid not null unique references brands_private.manufacturing_requests(id),
 po_id uuid not null unique references public.purchase_orders(id), tenant_id uuid not null,
 accepted_revision_id uuid not null, actor_id uuid not null, allocator_id uuid not null check(actor_id<>allocator_id),
 reservation_ids uuid[] not null, reason text not null, phase text not null check(phase in ('releasing','frozen')),
 released_at timestamptz not null default clock_timestamp()
);
alter table brands_private.rehearsal_production_releases enable row level security;
revoke all on brands_private.rehearsal_production_releases from public,anon,authenticated,service_role;

create or replace function brands_private.rehearsal_freeze_activated_order()
returns trigger language plpgsql security definer set search_path=pg_catalog as $$
declare a brands_private.rehearsal_activation_receipts;
begin
 select * into a from brands_private.rehearsal_activation_receipts where order_id=old.id;
 if found then
  if tg_op='UPDATE' and a.phase='creating' and a.actor_id=auth.uid() and (to_jsonb(new)-'current_tags'-'updated_at')=(to_jsonb(old)-'current_tags'-'updated_at') then return new;end if;
  if tg_op='UPDATE' and a.phase='frozen' and exists(select 1 from brands_private.rehearsal_production_releases pr where pr.order_id=old.id and pr.tenant_id=old.tenant_id and pr.actor_id=auth.uid() and pr.phase='releasing') then
   if old.status='confirmed' and old.pipeline_stage='received' and new.status='in_production' and new.pipeline_stage='preflight' and new.production_detail_stage='preflight' and new.production_hold_reason is null
    and (to_jsonb(new)-'status'-'pipeline_stage'-'production_hold_reason'-'updated_at')=(to_jsonb(old)-'status'-'pipeline_stage'-'production_hold_reason'-'updated_at') then return new;end if;
   -- The existing stage trigger updates only its derived tag cache.
   if old.status='in_production' and new.status='in_production' and pg_trigger_depth()>1
    and (to_jsonb(new)-'current_tags'-'updated_at')=(to_jsonb(old)-'current_tags'-'updated_at')
    and new.current_tags=(select coalesce(jsonb_agg(distinct role_key),'[]') from public.order_tags where order_id=old.id and resolved_at is null) then return new;end if;
  end if;
  raise exception 'Manufacturing preparation hold' using errcode='42501';
 end if;
 if tg_op='DELETE' then return old;end if;return new;
end $$;

create function public.rehearse_brands_release_production(p_request_id uuid,p_order_id uuid,p_po_id uuid,p_expected_revision uuid,p_reason text)
returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
declare a brands_private.rehearsal_activation_receipts; al brands_private.rehearsal_customer_allocations; pr brands_private.rehearsal_production_releases; o public.orders; i public.opps_invoices; q public.opps_quotes; d jsonb; financial jsonb; before_ledger jsonb; after_ledger jsonb; before_moves jsonb; after_moves jsonb; before_res jsonb; after_res jsonb; before_stock jsonb; after_stock jsonb; history_count bigint; after_history bigint; released_order public.orders;
begin
 perform brands_private.require_preparation_reviewer();
 if coalesce(public.current_user_app_role(),'') not in ('admin','manager') then raise exception 'Production release authority required' using errcode='42501';end if;
 if current_setting('transaction_isolation')<>'read committed' then raise exception 'Release retry read committed' using errcode='40001';end if;
 if p_expected_revision is null or char_length(btrim(coalesce(p_reason,''))) not between 8 and 500 then raise exception 'Explicit release decision required' using errcode='22023';end if;
 select * into a from brands_private.rehearsal_activation_receipts where request_id=p_request_id and order_id=p_order_id and phase='frozen' and public.can_access_tenant(tenant_id) for update;
 if not found or not exists(select 1 from public.tenant_memberships m where m.auth_user_id=auth.uid() and m.tenant_id=a.tenant_id and m.status='active' and m.tenant_role in ('owner','admin','manager')) then raise exception 'Tenant release authority required' using errcode='42501';end if;
 select * into i from public.opps_invoices where id=a.invoice_id and tenant_id=a.tenant_id and customer_id=a.client_id and source_order_id=a.order_id for update;
 select * into o from public.orders where id=a.order_id and tenant_id=a.tenant_id and client_id=a.client_id and source_invoice_id=a.invoice_id and source_quote_id=a.quote_id and is_test and excluded_from_reports and not coalesce(is_archived,false) for update;
 if i.id is null or o.id is null then raise exception 'Order unavailable' using errcode='42501';end if;
 select * into q from public.opps_quotes where id=a.quote_id and tenant_id=a.tenant_id and customer_id=a.client_id and converted_order_id=o.id and converted_invoice_id=i.id and status='converted' and accepted_revision_id=p_expected_revision and current_revision_id=p_expected_revision and published_revision_id=p_expected_revision for share;
 if not found or a.accepted_revision_id is distinct from p_expected_revision then raise exception 'Accepted revision changed' using errcode='40001';end if;
 financial:=brands_private.manufacturing_financial_status(i.id,i.customer_id,i.tenant_id);
 if financial->>'financial_state' is distinct from 'manual_evidence_reviewed' or financial->>'relation_state' is distinct from 'linked' then raise exception 'Financial release review required' using errcode='42501';end if;
 select coalesce(jsonb_agg(to_jsonb(p) order by p.id),'[]') into before_ledger from public.invoice_payments p where p.invoice_id=i.id;
 if before_ledger is distinct from a.ledger_snapshot then raise exception 'Ledger changed' using errcode='40001';end if;
 select * into al from brands_private.rehearsal_customer_allocations where order_id=o.id and po_id=p_po_id and request_id=p_request_id and tenant_id=o.tenant_id and phase='frozen' for update;
 if not found then raise exception 'Completed allocation required' using errcode='23514';end if;
 if al.actor_id=auth.uid() then raise exception 'Independent production release required' using errcode='42501';end if;
 select * into pr from brands_private.rehearsal_production_releases where order_id=o.id for update;
 if found then
  if pr.phase<>'frozen' or pr.actor_id<>auth.uid() or pr.po_id<>p_po_id or pr.accepted_revision_id<>p_expected_revision or pr.reason is distinct from btrim(p_reason) or pr.reservation_ids is distinct from al.reservation_ids or o.status<>'in_production' or o.pipeline_stage<>'preflight' then raise exception 'Existing release requires review' using errcode='40001';end if;
  return jsonb_build_object('order_id',o.id,'status',o.status,'pipeline_stage',o.pipeline_stage,'replayed',true,'historical_release',true,'stock_consumed',false,'dispatch_enabled',false);
 end if;
 if o.status<>'confirmed' or o.pipeline_stage<>'received' or o.production_detail_stage is distinct from 'preflight' or o.print_type is distinct from 'none' or o.payment_status is distinct from 'reconciliation_required' or o.deposit_paid<>0 or exists(select 1 from jsonb_array_elements(o.products) x where x->>'production_scope' is distinct from 'blank_only' or nullif(x->>'inventory_item_id','') is not null or nullif(x->>'client_product_id','') is not null) then raise exception 'Blank release scope required' using errcode='23514';end if;
 -- Reuse the exact allocation/receipt validation, but ONLY an existing allocation replay is acceptable.
 d:=public.rehearse_brands_allocate_received_stock(p_request_id,p_order_id,p_po_id);
 if d->>'all_reserved' is distinct from 'true' or d->>'replayed' is distinct from 'true' or d->>'created_count' is distinct from '0' or d->'reservation_ids' is distinct from to_jsonb(al.reservation_ids) then raise exception 'Allocation revalidation failed' using errcode='23514';end if;
 if public._compute_order_line_production_readiness(o.id)->>'order_readiness' is distinct from 'ready' then raise exception 'Existing production readiness blocked' using errcode='23514';end if;
 select coalesce(jsonb_agg(to_jsonb(m) order by m.id),'[]') into before_moves from public.inventory_movements m where m.related_order_id=o.id or m.related_purchase_order_id=p_po_id;
 select coalesce(jsonb_agg(to_jsonb(rr) order by rr.id),'[]') into before_res from public.inventory_variant_reservations rr where rr.order_id=o.id;
 select coalesce(jsonb_agg(jsonb_build_object('id',v.id,'on_hand',v.on_hand_qty,'verified',v.balance_verified_at) order by v.id),'[]') into before_stock from public.inventory_variants v where v.tenant_id=o.tenant_id and v.id in(select (j->>'variant_id')::uuid from jsonb_array_elements(al.plan) j);
 select count(*) into history_count from public.order_stage_history h where h.order_id=o.id;
 insert into brands_private.rehearsal_production_releases(order_id,request_id,po_id,tenant_id,accepted_revision_id,actor_id,allocator_id,reservation_ids,reason,phase)
 values(o.id,p_request_id,p_po_id,o.tenant_id,p_expected_revision,auth.uid(),al.actor_id,al.reservation_ids,btrim(p_reason),'releasing');
 update public.orders set status='in_production',pipeline_stage='preflight',production_hold_reason=null where id=o.id and status='confirmed';
 select * into released_order from public.orders where id=o.id;
 select coalesce(jsonb_agg(to_jsonb(p) order by p.id),'[]') into after_ledger from public.invoice_payments p where p.invoice_id=i.id;
 select coalesce(jsonb_agg(to_jsonb(m) order by m.id),'[]') into after_moves from public.inventory_movements m where m.related_order_id=o.id or m.related_purchase_order_id=p_po_id;
 select coalesce(jsonb_agg(to_jsonb(rr) order by rr.id),'[]') into after_res from public.inventory_variant_reservations rr where rr.order_id=o.id;
 select coalesce(jsonb_agg(jsonb_build_object('id',v.id,'on_hand',v.on_hand_qty,'verified',v.balance_verified_at) order by v.id),'[]') into after_stock from public.inventory_variants v where v.tenant_id=o.tenant_id and v.id in(select (j->>'variant_id')::uuid from jsonb_array_elements(al.plan) j);
 select count(*) into after_history from public.order_stage_history h where h.order_id=o.id;
 if released_order.status is distinct from 'in_production' or released_order.pipeline_stage is distinct from 'preflight' or released_order.production_hold_reason is not null or not released_order.is_test or not released_order.excluded_from_reports
 or (to_jsonb(released_order)-'status'-'pipeline_stage'-'production_hold_reason'-'updated_at'-'current_tags') is distinct from (to_jsonb(o)-'status'-'pipeline_stage'-'production_hold_reason'-'updated_at'-'current_tags')
 or before_ledger is distinct from after_ledger or before_moves is distinct from after_moves or before_res is distinct from after_res or before_stock is distinct from after_stock or after_history<>history_count+1
 or brands_private.manufacturing_financial_status(i.id,i.customer_id,i.tenant_id)->>'financial_state' is distinct from 'manual_evidence_reviewed' then raise exception 'Release invariant failed';end if;
 update brands_private.rehearsal_production_releases set phase='frozen' where order_id=o.id;
 return jsonb_build_object('order_id',o.id,'status','in_production','pipeline_stage','preflight','replayed',false,'stock_consumed',false,'dispatch_enabled',false);
end $$;
revoke all on function public.rehearse_brands_release_production(uuid,uuid,uuid,uuid,text) from public,anon,authenticated,service_role;
grant execute on function public.rehearse_brands_release_production(uuid,uuid,uuid,uuid,text) to authenticated;
