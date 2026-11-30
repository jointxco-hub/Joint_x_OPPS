-- REVIEW ONLY after production release, in BEGIN/ROLLBACK. One exact reservation per pick.
-- Preserve legacy availability semantics except for the pilot's immutable pick history.
create table brands_private.rehearsal_stock_picks(
 id uuid primary key default gen_random_uuid(), order_id uuid not null references public.orders(id),
 tenant_id uuid not null, reservation_id uuid not null references public.inventory_variant_reservations(id),
 variant_id uuid not null, inventory_product_id uuid not null, actor_id uuid not null,
 pick_reference text not null, evidence text not null, quantity integer not null check(quantity>0),
 before_qty numeric not null, after_qty numeric not null check(after_qty>=0),
 result_status text not null check(result_status in ('active','consumed')),
 movement_id uuid unique references public.inventory_movements(id), phase text not null check(phase in ('posting','frozen')),
 created_at timestamptz not null default clock_timestamp(), check(after_qty=before_qty-quantity),
 check((phase='frozen')=(movement_id is not null))
);
create unique index brands_pick_reference on brands_private.rehearsal_stock_picks(tenant_id,order_id,lower(pick_reference));
alter table brands_private.rehearsal_stock_picks enable row level security;
revoke all on brands_private.rehearsal_stock_picks from public,anon,authenticated,service_role;
-- Use canonical order_pick movements for the public read model rather than a private helper.
-- Pilot reservations identified by their server-generated prefix; all other reservations unchanged.
create or replace view public.inventory_variant_availability_v with (security_invoker=true) as
 select iv.tenant_id,iv.id as inventory_variant_id,iv.inventory_product_id,iv.internal_sku,iv.colour_name,iv.size_name,iv.is_active as variant_is_active,iv.on_hand_qty,iv.balance_verified_at,
 coalesce(r.reserved_qty,0::numeric) as reserved_qty,iv.on_hand_qty-coalesce(r.reserved_qty,0::numeric) as available_qty
 from public.inventory_variants iv left join (
 select rr.inventory_variant_id,sum(rr.quantity-case when rr.idempotency_key like 'BRANDS-RECEIVED-ALLOCATE:%' then coalesce((select -sum(m.quantity_delta) from public.inventory_movements m where m.related_reservation_id=rr.id and m.related_order_id=rr.order_id and m.tenant_id=rr.tenant_id and m.movement_type='order_pick' and m.quantity_delta<0),0) else 0 end) as reserved_qty
 from public.inventory_variant_reservations rr where rr.status='active' group by rr.inventory_variant_id
 ) r on r.inventory_variant_id=iv.id;
create or replace function brands_private.rehearsal_reservation_capacity()
returns trigger language plpgsql security definer set search_path=pg_catalog as $$
declare v public.inventory_variants; s public.order_line_component_snapshots; o public.orders; target numeric; held numeric; old_id uuid; line_count int;
begin
 if tg_op='UPDATE' then
  if (new.id,new.tenant_id,new.order_id,new.line_id,new.order_line_component_snapshot_id,new.inventory_variant_id) is distinct from (old.id,old.tenant_id,old.order_id,old.line_id,old.order_line_component_snapshot_id,old.inventory_variant_id) then raise exception 'RESERVATION_IDENTITY_IMMUTABLE' using errcode='23514';end if;
  old_id:=old.id;
  if new.status<>'active' or (old.status='active' and new.quantity<=old.quantity) then return new;end if;
 elsif new.status<>'active' then return new;end if;
 if current_setting('transaction_isolation')<>'read committed' then raise exception 'RESERVATION_RETRY_READ_COMMITTED' using errcode='40001';end if;
 -- Every active allocation path must take the same lock. Volatile trigger
 -- queries at READ COMMITTED see committed allocations after waiting.
 select * into v from public.inventory_variants where id=new.inventory_variant_id and tenant_id=new.tenant_id for update;
 if not found or not v.is_active or not exists(select 1 from public.inventory_products where id=v.inventory_product_id and tenant_id=v.tenant_id and is_active) then raise exception 'RESERVATION_VARIANT_UNAVAILABLE' using errcode='23514';end if;
 if v.balance_verified_at is null or v.balance_verified_at>now() or v.balance_verified_at<now()-interval '24 hours' or v.on_hand_qty<0 or v.on_hand_qty<>trunc(v.on_hand_qty) then raise exception 'RESERVATION_STOCK_UNVERIFIED' using errcode='23514';end if;
 select * into s from public.order_line_component_snapshots where id=new.order_line_component_snapshot_id and tenant_id=new.tenant_id and order_id=new.order_id and line_id=new.line_id and is_current and inventory_product_id=v.inventory_product_id and resolved_inventory_variant_id=v.id;
 select * into o from public.orders where id=new.order_id and tenant_id=new.tenant_id and not coalesce(is_archived,false);
 if s.id is null or o.id is null then raise exception 'RESERVATION_SNAPSHOT_MISMATCH' using errcode='23514';end if;
 select count(*),max((x->>'quantity')::numeric*s.quantity_per_unit) into line_count,target from jsonb_array_elements(o.products) x where x->>'line_id'=new.line_id and x->>'line_role'='product';
 if line_count<>1 or target is null or target<=0 or new.quantity<>trunc(new.quantity) or new.quantity<=0 or new.quantity>target then raise exception 'RESERVATION_QUANTITY_MISMATCH' using errcode='23514';end if;
 if exists(select 1 from public.inventory_variant_reservations r where r.inventory_variant_id=v.id and r.status='active' and r.tenant_id is distinct from v.tenant_id) then raise exception 'RESERVATION_TENANT_REVIEW' using errcode='23514';end if;
 select coalesce(sum(r.quantity-case when exists(select 1 from brands_private.rehearsal_customer_allocations ca where ca.order_id=r.order_id) then coalesce((select sum(p.quantity) from brands_private.rehearsal_stock_picks p where p.reservation_id=r.id and p.phase='frozen'),0) else 0 end),0) into held from public.inventory_variant_reservations r where r.inventory_variant_id=v.id and r.status='active' and r.id is distinct from old_id;
 if held<>trunc(held) or held+new.quantity>v.on_hand_qty then raise exception 'RESERVATION_CAPACITY_EXCEEDED' using errcode='23514';end if;
 return new;
end $$;

create or replace function brands_private.rehearsal_allocation_hold()
returns trigger language plpgsql security definer set search_path=pg_catalog as $$
begin
 if tg_op<>'INSERT' then
  if exists(select 1 from brands_private.rehearsal_activation_receipts a where a.order_id=old.order_id) then
   if tg_op='UPDATE' and old.status='active' and (to_jsonb(new)-'status'-'updated_at')=(to_jsonb(old)-'status'-'updated_at')
   and exists(select 1 from brands_private.rehearsal_stock_picks p join public.inventory_movements m on m.related_reservation_id=p.reservation_id and m.reason='Brands pick '||p.id::text
    where p.reservation_id=old.id and p.order_id=old.order_id and p.actor_id=auth.uid() and p.phase='posting' and p.result_status=new.status and m.quantity_delta=-p.quantity and m.created_by=p.actor_id) then return new;end if;
   raise exception 'Brands allocation held' using errcode='42501';end if;
  if tg_op='DELETE' then return old;end if;
 end if;
 if exists(select 1 from brands_private.rehearsal_activation_receipts a where a.order_id=new.order_id) then
  if tg_op<>'INSERT' or not exists(select 1 from brands_private.rehearsal_customer_allocations a cross join lateral jsonb_array_elements(a.plan) j
    where a.order_id=new.order_id and a.tenant_id=new.tenant_id and a.actor_id=auth.uid() and a.phase='allocating'
    and new.created_by=a.actor_id and new.status='active' and new.released_reason is null
    and j->>'snapshot_id'=new.order_line_component_snapshot_id::text and j->>'variant_id'=new.inventory_variant_id::text and j->>'line_id'=new.line_id
    and (j->>'quantity')::numeric=new.quantity and j->>'key'=new.idempotency_key) then raise exception 'Brands allocation authority required' using errcode='42501';end if;
 end if;
 return new;
end $$;

create or replace function brands_private.rehearsal_receive_movement_hold()
returns trigger language plpgsql security definer set search_path=pg_catalog as $$
begin
 if tg_op<>'INSERT' then
  if exists(select 1 from brands_private.rehearsal_purchase_receipts r where r.po_id=old.related_purchase_order_id or r.order_id=old.related_order_id) then raise exception 'Brands receipt movement held' using errcode='42501';end if;
  if tg_op='DELETE' then return old;end if;
 end if;
 if exists(select 1 from brands_private.rehearsal_purchase_receipts r where r.po_id=new.related_purchase_order_id or r.order_id=new.related_order_id) then
  if tg_op='INSERT' and exists(select 1 from brands_private.rehearsal_stock_picks p where p.phase='posting' and p.actor_id=auth.uid() and p.order_id=new.related_order_id and p.tenant_id=new.tenant_id and p.reservation_id=new.related_reservation_id and p.variant_id=new.inventory_variant_id and p.inventory_product_id=new.inventory_product_id and new.movement_type='order_pick' and new.inventory_id is null and new.related_purchase_order_id is null and new.quantity_before=p.before_qty and new.quantity_after=p.after_qty and new.quantity_delta=-p.quantity and new.created_by=p.actor_id and new.reason='Brands pick '||p.id::text) then return new;end if;
  if tg_op<>'INSERT' or not exists(select 1 from brands_private.rehearsal_goods_receipts gr join brands_private.rehearsal_goods_receipt_lines gl on gl.receipt_id=gr.id
    where gr.phase='posting' and gr.actor_id=auth.uid() and gl.movement_id=new.id and gr.po_id=new.related_purchase_order_id and gr.order_id=new.related_order_id and gr.tenant_id=new.tenant_id
    and new.movement_type='receive' and new.inventory_id is null and new.inventory_variant_id=gl.variant_id and new.inventory_product_id=gl.inventory_product_id and new.inventory_supplier_variant_id=gl.supplier_variant_id and new.inventory_supplier_product_id=gl.supplier_product_id
    and new.quantity_before=gl.before_qty and new.quantity_after=gl.after_qty and new.quantity_delta=gl.accepted_qty and new.location=gr.location and new.created_by=gr.actor_id and new.related_reservation_id is null) then raise exception 'Brands receipt movement authority required' using errcode='42501';end if;
 end if;
 return new;
end $$;

create function public.rehearse_brands_pick_stock(p_request_id uuid,p_order_id uuid,p_reservation_id uuid,p_pick_reference text,p_quantity numeric,p_evidence text)
returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
declare a brands_private.rehearsal_activation_receipts; pr brands_private.rehearsal_production_releases; al brands_private.rehearsal_customer_allocations; o public.orders; i public.opps_invoices; rr public.inventory_variant_reservations; v public.inventory_variants; prior brands_private.rehearsal_stock_picks; pid uuid:=gen_random_uuid(); picked numeric; remaining numeric; held numeric; st text; result jsonb; mid uuid; ledger jsonb; ledger_after jsonb; actual public.inventory_movements; open_count int;
begin
 perform brands_private.require_preparation_reviewer();
 if coalesce(public.current_user_app_role(),'') not in ('admin','manager') then raise exception 'Stock picking authority required' using errcode='42501';end if;
 if current_setting('transaction_isolation')<>'read committed' then raise exception 'Pick retry read committed' using errcode='40001';end if;
 if p_reservation_id is null or p_quantity is null or p_quantity<=0 or p_quantity<>trunc(p_quantity) or p_quantity>1000000 or char_length(btrim(coalesce(p_pick_reference,''))) not between 3 and 160 or char_length(btrim(coalesce(p_evidence,''))) not between 8 and 500 then raise exception 'Invalid pick confirmation' using errcode='22023';end if;
 select * into a from brands_private.rehearsal_activation_receipts where request_id=p_request_id and order_id=p_order_id and phase='frozen' and public.can_access_tenant(tenant_id) for update;
 if not found or not exists(select 1 from public.tenant_memberships m where m.auth_user_id=auth.uid() and m.tenant_id=a.tenant_id and m.status='active' and m.tenant_role in ('owner','admin','manager')) then raise exception 'Tenant pick authority required' using errcode='42501';end if;
 select * into i from public.opps_invoices where id=a.invoice_id and tenant_id=a.tenant_id and customer_id=a.client_id and source_order_id=a.order_id for update;
 select * into o from public.orders where id=a.order_id and tenant_id=a.tenant_id and source_invoice_id=a.invoice_id and source_quote_id=a.quote_id and client_id=a.client_id and is_test and excluded_from_reports and not coalesce(is_archived,false) for update;
 if i.id is null or o.id is null or brands_private.manufacturing_financial_status(i.id,i.customer_id,i.tenant_id)->>'financial_state' is distinct from 'manual_evidence_reviewed' then raise exception 'Financial or order review' using errcode='42501';end if;
 select coalesce(jsonb_agg(to_jsonb(p) order by p.id),'[]') into ledger from public.invoice_payments p where p.invoice_id=i.id;
 if ledger is distinct from a.ledger_snapshot then raise exception 'Ledger changed' using errcode='40001';end if;
 select * into pr from brands_private.rehearsal_production_releases where order_id=o.id and request_id=p_request_id and tenant_id=o.tenant_id and accepted_revision_id=a.accepted_revision_id and phase='frozen' for update;
 if not found or o.status<>'in_production' or o.pipeline_stage<>'preflight' then raise exception 'Production release required' using errcode='23514';end if;
 select * into al from brands_private.rehearsal_customer_allocations where order_id=o.id and po_id=pr.po_id and request_id=p_request_id and tenant_id=o.tenant_id and phase='frozen' and reservation_ids=pr.reservation_ids for update;
 if not found or not p_reservation_id=any(al.reservation_ids) then raise exception 'Exact order reservation required' using errcode='42501';end if;
 select * into rr from public.inventory_variant_reservations where id=p_reservation_id and tenant_id=o.tenant_id and order_id=o.id for update;
 if not found or not exists(select 1 from jsonb_array_elements(al.plan) j join public.order_line_component_snapshots s on s.id=rr.order_line_component_snapshot_id and s.order_id=o.id and s.tenant_id=o.tenant_id and s.is_current and s.resolved_inventory_variant_id=rr.inventory_variant_id and s.component_type='blank_garment' where j->>'snapshot_id'=s.id::text and j->>'variant_id'=rr.inventory_variant_id::text and j->>'line_id'=rr.line_id and j->>'key'=rr.idempotency_key and (j->>'quantity')::numeric=rr.quantity) then raise exception 'Reservation snapshot changed' using errcode='40001';end if;
 select * into prior from brands_private.rehearsal_stock_picks p where p.tenant_id=o.tenant_id and p.order_id=o.id and lower(p.pick_reference)=lower(btrim(p_pick_reference)) for update;
 if found then
  if prior.phase<>'frozen' or prior.actor_id<>auth.uid() or prior.reservation_id<>rr.id or prior.quantity<>p_quantity or prior.evidence is distinct from btrim(p_evidence) then raise exception 'Existing pick requires review' using errcode='40001';end if;
  return jsonb_build_object('pick_id',prior.id,'movement_id',prior.movement_id,'picked_now',prior.quantity,'replayed',true,'historical_pick',true,'dispatch_enabled',false);
 end if;
 if rr.status<>'active' then raise exception 'Active reservation required' using errcode='23514';end if;
 select * into v from public.inventory_variants where id=rr.inventory_variant_id and tenant_id=o.tenant_id and is_active for update;
 if not found or v.balance_verified_at is null or v.balance_verified_at>now() or v.balance_verified_at<now()-interval '24 hours' or v.on_hand_qty<>trunc(v.on_hand_qty) then raise exception 'Verified physical stock required' using errcode='23514';end if;
 select coalesce(sum(p.quantity),0) into picked from brands_private.rehearsal_stock_picks p where p.reservation_id=rr.id and p.phase='frozen';
 if exists(select 1 from public.inventory_movements m where m.related_reservation_id=rr.id and not exists(select 1 from brands_private.rehearsal_stock_picks p where p.movement_id=m.id and p.phase='frozen' and p.quantity=-m.quantity_delta and m.movement_type='order_pick')) then raise exception 'Pick ledger requires review' using errcode='23514';end if;
 remaining:=rr.quantity-picked-p_quantity;
 if remaining<0 then raise exception 'Pick exceeds remaining reservation' using errcode='23514';end if;
 select coalesce(sum(r.quantity-case when exists(select 1 from brands_private.rehearsal_customer_allocations ca where ca.order_id=r.order_id) then coalesce((select sum(p.quantity) from brands_private.rehearsal_stock_picks p where p.reservation_id=r.id and p.phase='frozen'),0) else 0 end),0) into held from public.inventory_variant_reservations r where r.inventory_variant_id=v.id and r.status='active';
 if held>v.on_hand_qty or held<0 or p_quantity>v.on_hand_qty then raise exception 'Reserved stock shortfall' using errcode='23514';end if;
 st:=case when remaining=0 then 'consumed' else 'active' end;
 insert into brands_private.rehearsal_stock_picks(id,order_id,tenant_id,reservation_id,variant_id,inventory_product_id,actor_id,pick_reference,evidence,quantity,before_qty,after_qty,result_status,phase)
 values(pid,o.id,o.tenant_id,rr.id,v.id,v.inventory_product_id,auth.uid(),btrim(p_pick_reference),btrim(p_evidence),p_quantity,v.on_hand_qty,v.on_hand_qty-p_quantity,st,'posting');
 result:=public.inventory_consume_reservation(o.tenant_id,rr.id,p_quantity,'order_pick','Brands pick '||pid::text);
 mid:=(result->'movement'->>'id')::uuid;
 select * into actual from public.inventory_movements where id=mid and related_reservation_id=rr.id and related_order_id=o.id and tenant_id=o.tenant_id and movement_type='order_pick' and quantity_before=v.on_hand_qty and quantity_after=v.on_hand_qty-p_quantity and quantity_delta=-p_quantity and created_by=auth.uid();
 if not found or result->>'resulting_status' is distinct from st or (result->>'remaining_quantity')::numeric is distinct from remaining then raise exception 'Canonical pick mismatch';end if;
 update brands_private.rehearsal_stock_picks set movement_id=mid,phase='frozen' where id=pid;
 select coalesce(jsonb_agg(to_jsonb(p) order by p.id),'[]') into ledger_after from public.invoice_payments p where p.invoice_id=i.id;
 if ledger_after is distinct from ledger or not exists(select 1 from public.inventory_variants where id=v.id and on_hand_qty=v.on_hand_qty-p_quantity) or not exists(select 1 from public.inventory_variant_reservations where id=rr.id and status=st and quantity=rr.quantity) or not exists(select 1 from public.orders where id=o.id and status='in_production' and pipeline_stage='preflight' and payment_status='reconciliation_required') then raise exception 'Pick invariant';end if;
 select count(*) into open_count from public.inventory_variant_reservations where order_id=o.id and status='active';
 return jsonb_build_object('pick_id',pid,'movement_id',mid,'picked_now',p_quantity,'remaining',remaining,'reservation_status',st,'all_picked',open_count=0,'replayed',false,'dispatch_enabled',false);
end $$;
revoke all on function public.rehearse_brands_pick_stock(uuid,uuid,uuid,text,numeric,text) from public,anon,authenticated,service_role;
grant execute on function public.rehearse_brands_pick_stock(uuid,uuid,uuid,text,numeric,text) to authenticated;
