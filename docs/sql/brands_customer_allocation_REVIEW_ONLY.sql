-- REVIEW ONLY. Apply after goods receiving inside a staging rollback transaction.
-- All-or-nothing allocation for a fully received single-order PO; no stock consumption.
create table brands_private.rehearsal_customer_allocations(
 order_id uuid primary key references public.orders(id), po_id uuid not null unique references public.purchase_orders(id),
 request_id uuid not null unique references brands_private.manufacturing_requests(id), tenant_id uuid not null,
 actor_id uuid not null, plan jsonb not null, reservation_ids uuid[] not null default '{}',
 phase text not null check(phase in ('allocating','frozen')), created_at timestamptz not null default clock_timestamp()
);
alter table brands_private.rehearsal_customer_allocations enable row level security;
revoke all on brands_private.rehearsal_customer_allocations from public,anon,authenticated,service_role;
create function brands_private.rehearsal_reservation_capacity()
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
 select coalesce(sum(r.quantity),0) into held from public.inventory_variant_reservations r where r.inventory_variant_id=v.id and r.status='active' and r.id is distinct from old_id;
 if held<>trunc(held) or held+new.quantity>v.on_hand_qty then raise exception 'RESERVATION_CAPACITY_EXCEEDED' using errcode='23514';end if;
 return new;
end $$;
revoke all on function brands_private.rehearsal_reservation_capacity() from public,anon,authenticated,service_role;
create trigger brands_rehearsal_reservation_capacity before insert or update on public.inventory_variant_reservations for each row execute function brands_private.rehearsal_reservation_capacity();

-- Protect every activated manufacturing order from legacy direct reservation paths.
create function brands_private.rehearsal_allocation_hold()
returns trigger language plpgsql security definer set search_path=pg_catalog as $$
begin
 if tg_op<>'INSERT' then
  if exists(select 1 from brands_private.rehearsal_activation_receipts a where a.order_id=old.order_id) then raise exception 'Brands allocation held' using errcode='42501';end if;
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
revoke all on function brands_private.rehearsal_allocation_hold() from public,anon,authenticated,service_role;
create trigger aaa_brands_rehearsal_allocation_hold before insert or update or delete on public.inventory_variant_reservations for each row execute function brands_private.rehearsal_allocation_hold();

create function public.rehearse_brands_allocate_received_stock(p_request_id uuid,p_order_id uuid,p_po_id uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
declare a brands_private.rehearsal_activation_receipts; r brands_private.rehearsal_purchase_receipts; po public.purchase_orders; o public.orders; i public.opps_invoices; al brands_private.rehearsal_customer_allocations; d jsonb; x jsonb; s public.order_line_component_snapshots; item jsonb; plan jsonb:='[]'; ids uuid[]:='{}'; res jsonb; key text; required numeric; before_ledger jsonb; after_ledger jsonb; before_moves jsonb; after_moves jsonb; before_stock jsonb; after_stock jsonb; actual_ids uuid[]; purchased numeric;
begin
 perform brands_private.require_preparation_reviewer();
 if coalesce(public.current_user_app_role(),'') not in ('admin','manager') then raise exception 'Allocation authority required' using errcode='42501';end if;
 if current_setting('transaction_isolation')<>'read committed' then raise exception 'Allocation retry read committed' using errcode='40001';end if;
 select * into a from brands_private.rehearsal_activation_receipts where request_id=p_request_id and order_id=p_order_id and phase='frozen' and public.can_access_tenant(tenant_id) for update;
 if not found or not exists(select 1 from public.tenant_memberships m where m.auth_user_id=auth.uid() and m.tenant_id=a.tenant_id and m.status='active' and m.tenant_role in ('owner','admin','manager')) then raise exception 'Tenant allocation authority required' using errcode='42501';end if;
 select * into i from public.opps_invoices where id=a.invoice_id and tenant_id=a.tenant_id and customer_id=a.client_id and source_order_id=a.order_id for update;
 select * into o from public.orders where id=a.order_id and tenant_id=a.tenant_id and client_id=a.client_id and source_invoice_id=a.invoice_id and source_quote_id=a.quote_id and status='confirmed' and is_test and excluded_from_reports for update;
 if i.id is null or o.id is null or brands_private.manufacturing_financial_status(i.id,i.customer_id,i.tenant_id)->>'financial_state' is distinct from 'manual_evidence_reviewed' then raise exception 'Financial or order review' using errcode='42501';end if;
 select coalesce(jsonb_agg(to_jsonb(p) order by p.id),'[]') into before_ledger from public.invoice_payments p where p.invoice_id=i.id;
 if before_ledger is distinct from a.ledger_snapshot then raise exception 'Ledger changed' using errcode='40001';end if;
 select * into r from brands_private.rehearsal_purchase_receipts where order_id=o.id and request_id=p_request_id and po_id=p_po_id and tenant_id=o.tenant_id and phase='frozen' for update;
 if not found then raise exception 'Purchase unavailable' using errcode='42501';end if;
 select z.* into po from public.purchase_orders z where z.id=r.po_id and z.linked_order_id=o.id and z.tenant_id=o.tenant_id and z.supplier_id=r.supplier_id and z.supplier_ids=array[r.supplier_id] and not z.is_archived and z.items=r.items and z.total=r.subtotal and z.subtotal=r.subtotal and z.total_amount=r.subtotal and z.tax=0 for update;
 if not found or po.status<>'received' or po.received_date is null then raise exception 'Complete receipt required' using errcode='23514';end if;
 if not exists(select 1 from brands_private.rehearsal_supplier_confirmations sc join brands_private.rehearsal_purchase_approvals ap on ap.po_id=sc.po_id where sc.po_id=po.id and sc.order_id=o.id and sc.tenant_id=o.tenant_id and sc.supplier_id=r.supplier_id and sc.phase='frozen' and sc.items=r.items and sc.confirmed_total=r.subtotal and ap.phase='frozen' and ap.order_id=o.id and ap.tenant_id=o.tenant_id and ap.items=r.items and ap.approved_total=r.subtotal and ap.approver_id=sc.approver_id) then raise exception 'Purchase authority unavailable' using errcode='42501';end if;
 -- Verify every receipt, movement and purchased variant; do not infer receipt from status alone.
 if not exists(select 1 from brands_private.rehearsal_goods_receipts g where g.po_id=po.id and g.phase='frozen' and g.result_status='received' and g.completed_date=po.received_date)
 or exists(select 1 from brands_private.rehearsal_goods_receipts g where g.po_id=po.id and (g.phase<>'frozen' or g.order_id<>o.id or g.tenant_id<>o.tenant_id or g.supplier_id<>r.supplier_id))
 or exists(select 1 from brands_private.rehearsal_goods_receipt_lines l join brands_private.rehearsal_goods_receipts g on g.id=l.receipt_id where g.po_id=po.id and (not exists(select 1 from jsonb_array_elements(r.items) j where j->>'inventory_variant_id'=l.variant_id::text and j->>'supplier_variant_id'=l.supplier_variant_id::text) or (l.accepted_qty>0 and not exists(select 1 from public.inventory_movements m where m.id=l.movement_id and m.tenant_id=o.tenant_id and m.related_purchase_order_id=po.id and m.related_order_id=o.id and m.movement_type='receive' and m.inventory_variant_id=l.variant_id and m.inventory_product_id=l.inventory_product_id and m.inventory_supplier_variant_id=l.supplier_variant_id and m.inventory_supplier_product_id=l.supplier_product_id and m.quantity_before=l.before_qty and m.quantity_after=l.after_qty and m.quantity_delta=l.accepted_qty and m.location=g.location and m.created_by=g.actor_id))))
 or exists(select 1 from public.inventory_movements m where (m.related_order_id=o.id or m.related_purchase_order_id=po.id) and not exists(select 1 from brands_private.rehearsal_goods_receipt_lines l join brands_private.rehearsal_goods_receipts g on g.id=l.receipt_id where g.po_id=po.id and l.movement_id=m.id and g.phase='frozen')) then raise exception 'Receipt ledger review required' using errcode='23514';end if;
 for item in select value from jsonb_array_elements(r.items) loop
  select coalesce(sum(l.accepted_qty),0) into purchased from brands_private.rehearsal_goods_receipt_lines l join brands_private.rehearsal_goods_receipts g on g.id=l.receipt_id where g.po_id=po.id and g.phase='frozen' and l.variant_id=(item->>'inventory_variant_id')::uuid and l.supplier_variant_id=(item->>'supplier_variant_id')::uuid;
  if purchased is distinct from (item->>'quantity')::numeric then raise exception 'Receipt quantity mismatch' using errcode='23514';end if;
 end loop;
 perform 1 from public.inventory_variants v join public.order_line_component_snapshots snap on snap.resolved_inventory_variant_id=v.id and snap.tenant_id=v.tenant_id where snap.order_id=o.id and snap.tenant_id=o.tenant_id and snap.is_current order by v.id for update of v;
 d:=public.admin_get_brands_stock_preparation(p_request_id);
 if d->>'order_id' is distinct from o.id::text or d->>'verified_stock_coverage' is distinct from 'true' then raise exception 'STOCK_REVIEW_REQUIRED' using errcode='23514';end if;
 for x in select value from jsonb_array_elements(d->'rows') order by value->>'variant_id' loop
  required:=(x->>'required_qty')::numeric;
  select * into strict s from public.order_line_component_snapshots where order_id=o.id and tenant_id=o.tenant_id and is_current and resolved_inventory_variant_id=(x->>'variant_id')::uuid and component_type='blank_garment';
  key:='BRANDS-RECEIVED-ALLOCATE:'||o.id::text||':'||s.id::text;
  plan:=plan||jsonb_build_array(jsonb_build_object('snapshot_id',s.id,'variant_id',s.resolved_inventory_variant_id,'line_id',s.line_id,'quantity',required,'key',key));
 end loop;
 if jsonb_array_length(plan)=0 then raise exception 'Empty allocation plan' using errcode='23514';end if;
 select * into al from brands_private.rehearsal_customer_allocations where order_id=o.id for update;
 if found then
  select coalesce(array_agg(rr.id order by rr.id),'{}') into actual_ids from public.inventory_variant_reservations rr where rr.order_id=o.id;
  if al.phase<>'frozen' or al.po_id<>po.id or al.request_id<>p_request_id or al.tenant_id<>o.tenant_id or al.plan is distinct from plan or al.reservation_ids is distinct from actual_ids or d->>'all_reserved' is distinct from 'true' or exists(select 1 from public.inventory_variant_reservations rr where rr.order_id=o.id and (rr.status<>'active' or rr.tenant_id<>o.tenant_id or not exists(select 1 from jsonb_array_elements(plan) j where j->>'snapshot_id'=rr.order_line_component_snapshot_id::text and j->>'variant_id'=rr.inventory_variant_id::text and j->>'line_id'=rr.line_id and (j->>'quantity')::numeric=rr.quantity and j->>'key'=rr.idempotency_key))) then raise exception 'Allocation replay review' using errcode='40001';end if;
  return jsonb_build_object('order_id',o.id,'purchase_order_id',po.id,'reservation_ids',actual_ids,'created_count',0,'all_reserved',true,'replayed',true,'release_enabled',false,'stock_deducted',false);
 end if;
 if exists(select 1 from public.inventory_variant_reservations where order_id=o.id) then raise exception 'Existing reservation review' using errcode='23514';end if;
 select coalesce(jsonb_agg(to_jsonb(m) order by m.id),'[]') into before_moves from public.inventory_movements m where m.related_order_id=o.id or m.related_purchase_order_id=po.id;
 select coalesce(jsonb_agg(jsonb_build_object('id',v.id,'on_hand',v.on_hand_qty,'verified',v.balance_verified_at) order by v.id),'[]') into before_stock from public.inventory_variants v where v.tenant_id=o.tenant_id and v.id in(select (j->>'variant_id')::uuid from jsonb_array_elements(plan) j);
 insert into brands_private.rehearsal_customer_allocations(order_id,po_id,request_id,tenant_id,actor_id,plan,phase) values(o.id,po.id,p_request_id,o.tenant_id,auth.uid(),plan,'allocating');
 for x in select value from jsonb_array_elements(plan) loop
  res:=public.inventory_reserve_variant(o.tenant_id,o.id,x->>'line_id',(x->>'snapshot_id')::uuid,(x->>'variant_id')::uuid,(x->>'quantity')::numeric,x->>'key');
  if res->'reservation'->>'id' is null or res->'reservation'->>'order_id' is distinct from o.id::text or res->'reservation'->>'order_line_component_snapshot_id' is distinct from x->>'snapshot_id' or res->'reservation'->>'inventory_variant_id' is distinct from x->>'variant_id' or (res->'reservation'->>'quantity')::numeric is distinct from (x->>'quantity')::numeric or res->>'stock_unverified' is distinct from 'false' then raise exception 'Reservation mismatch';end if;
  ids:=array_append(ids,(res->'reservation'->>'id')::uuid);
 end loop;
 select array_agg(z order by z) into ids from unnest(ids) z;
 d:=public.admin_get_brands_stock_preparation(p_request_id);
 select coalesce(jsonb_agg(to_jsonb(p) order by p.id),'[]') into after_ledger from public.invoice_payments p where p.invoice_id=i.id;
 select coalesce(jsonb_agg(to_jsonb(m) order by m.id),'[]') into after_moves from public.inventory_movements m where m.related_order_id=o.id or m.related_purchase_order_id=po.id;
 select coalesce(jsonb_agg(jsonb_build_object('id',v.id,'on_hand',v.on_hand_qty,'verified',v.balance_verified_at) order by v.id),'[]') into after_stock from public.inventory_variants v where v.tenant_id=o.tenant_id and v.id in(select (j->>'variant_id')::uuid from jsonb_array_elements(plan) j);
 select coalesce(array_agg(rr.id order by rr.id),'{}') into actual_ids from public.inventory_variant_reservations rr where rr.order_id=o.id;
 if d->>'all_reserved' is distinct from 'true' or before_ledger is distinct from after_ledger or before_moves is distinct from after_moves or before_stock is distinct from after_stock or ids is distinct from actual_ids then raise exception 'Final allocation invariant';end if;
 update brands_private.rehearsal_customer_allocations set phase='frozen',reservation_ids=ids where order_id=o.id;
 return jsonb_build_object('order_id',o.id,'purchase_order_id',po.id,'reservation_ids',ids,'created_count',cardinality(ids),'all_reserved',true,'replayed',false,'release_enabled',false,'stock_deducted',false);
end $$;
revoke all on function public.rehearse_brands_allocate_received_stock(uuid,uuid,uuid) from public,anon,authenticated,service_role;
grant execute on function public.rehearse_brands_allocate_received_stock(uuid,uuid,uuid) to authenticated;
