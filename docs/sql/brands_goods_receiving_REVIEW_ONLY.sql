-- REVIEW ONLY; after supplier confirmation; staging rollback only.
-- Fixed pilot location, exact ordered SKUs, no replacements, payment, allocation or production release.
create table brands_private.rehearsal_goods_receipts(
 id uuid primary key, po_id uuid not null references public.purchase_orders(id),
 order_id uuid not null references public.orders(id), tenant_id uuid not null, supplier_id uuid not null,
 actor_id uuid not null, delivery_reference text not null, evidence text not null,
 location text not null check(location='Joint X staging receiving'), input_lines jsonb not null,
 result_status text not null check(result_status in ('partial','received')),
 completed_date date, phase text not null check(phase in ('posting','frozen')),
 created_at timestamptz not null default clock_timestamp(),
 check((result_status='received')=(completed_date is not null))
);
create unique index rehearsal_goods_delivery_unique on brands_private.rehearsal_goods_receipts(tenant_id,supplier_id,lower(delivery_reference));
create table brands_private.rehearsal_goods_receipt_lines(
 receipt_id uuid not null references brands_private.rehearsal_goods_receipts(id),
 variant_id uuid not null references public.inventory_variants(id),
 supplier_variant_id uuid not null references public.inventory_supplier_variants(id),
 supplier_product_id uuid not null references public.inventory_supplier_products(id),
 inventory_product_id uuid not null references public.inventory_products(id),
 accepted_qty integer not null check(accepted_qty>=0), damaged_qty integer not null check(damaged_qty>=0),
 before_qty numeric not null, after_qty numeric not null,
 movement_id uuid unique, primary key(receipt_id,variant_id),
 check(accepted_qty+damaged_qty>0),check(after_qty=before_qty+accepted_qty),
 check((accepted_qty>0)=(movement_id is not null))
);
alter table brands_private.rehearsal_goods_receipts enable row level security;
alter table brands_private.rehearsal_goods_receipt_lines enable row level security;
revoke all on brands_private.rehearsal_goods_receipts,brands_private.rehearsal_goods_receipt_lines from public,anon,authenticated,service_role;
create or replace function brands_private.rehearsal_purchase_hold()
returns trigger language plpgsql security definer set search_path=pg_catalog as $$
begin
 if tg_op<>'INSERT' then
  if exists(select 1 from brands_private.rehearsal_purchase_receipts r where r.po_id=old.id or r.order_id=old.linked_order_id) then
   if tg_op='UPDATE' and old.status='draft' and new.status='approved'
    and (to_jsonb(new)-'status'-'updated_at')=(to_jsonb(old)-'status'-'updated_at')
    and exists(select 1 from brands_private.rehearsal_purchase_approvals ap
      join brands_private.rehearsal_purchase_receipts r on r.po_id=ap.po_id
      where ap.po_id=old.id and ap.order_id=old.linked_order_id and ap.tenant_id=old.tenant_id
      and ap.approver_id=auth.uid() and ap.draft_actor_id=r.actor_id and ap.phase='authorizing'
      and r.phase='frozen' and ap.items=old.items and ap.approved_total=old.total
      and ap.quote_reference=r.quote_reference) then return new;end if;
   if tg_op='UPDATE' and old.status='approved' and new.status='ordered'
    and (to_jsonb(new)-'status'-'updated_at'-'order_date'-'expected_date'-'expected_delivery')=(to_jsonb(old)-'status'-'updated_at'-'order_date'-'expected_date'-'expected_delivery')
    and exists(select 1 from brands_private.rehearsal_supplier_confirmations sc
      join brands_private.rehearsal_purchase_approvals ap on ap.po_id=sc.po_id
      join brands_private.rehearsal_purchase_receipts r on r.po_id=sc.po_id
      where sc.po_id=old.id and sc.order_id=old.linked_order_id and sc.tenant_id=old.tenant_id
      and sc.supplier_id=old.supplier_id and sc.actor_id=auth.uid() and sc.phase='authorizing'
      and ap.phase='frozen' and r.phase='frozen' and sc.actor_id<>ap.approver_id
      and sc.items=old.items and sc.confirmed_total=old.total and sc.quote_reference=r.quote_reference
      and new.order_date=sc.order_date and new.expected_date=sc.expected_delivery and new.expected_delivery=sc.expected_delivery) then return new;end if;
   if tg_op='UPDATE' and old.status in ('ordered','partial') and new.status in ('partial','received')
    and (to_jsonb(new)-'status'-'updated_at'-'received_date')=(to_jsonb(old)-'status'-'updated_at'-'received_date')
    and exists(select 1 from brands_private.rehearsal_goods_receipts gr
      where gr.po_id=old.id and gr.order_id=old.linked_order_id and gr.tenant_id=old.tenant_id
      and gr.actor_id=auth.uid() and gr.phase='posting' and gr.result_status=new.status
      and new.received_date is not distinct from gr.completed_date) then return new;end if;
   raise exception 'Brands purchase held' using errcode='42501';
  end if;
  if tg_op='DELETE' then return old;end if;
 end if;
 if exists(select 1 from brands_private.rehearsal_activation_receipts a where a.order_id=new.linked_order_id) then
  if tg_op<>'INSERT' or not exists(select 1 from brands_private.rehearsal_purchase_receipts r where r.po_id=new.id and r.order_id=new.linked_order_id and r.tenant_id=new.tenant_id and r.supplier_id=new.supplier_id and r.actor_id=auth.uid() and r.phase='creating' and new.status='draft' and new.items=r.items and new.subtotal=r.subtotal and new.total=r.subtotal and new.total_amount=r.subtotal and new.tax=0 and not new.is_archived and new.received_date is null) then raise exception 'Brands purchase draft authority required' using errcode='42501';end if;
 end if;
 return new;
end $$;



-- Hold order-linked receive movements against direct insertion, alteration or deletion.
create function brands_private.rehearsal_receive_movement_hold()
returns trigger language plpgsql security definer set search_path=pg_catalog as $$
begin
 if tg_op<>'INSERT' then
  if exists(select 1 from brands_private.rehearsal_purchase_receipts r where r.po_id=old.related_purchase_order_id or r.order_id=old.related_order_id) then raise exception 'Brands receipt movement held' using errcode='42501';end if;
  if tg_op='DELETE' then return old;end if;
 end if;
 if exists(select 1 from brands_private.rehearsal_purchase_receipts r where r.po_id=new.related_purchase_order_id or r.order_id=new.related_order_id) then
  if tg_op<>'INSERT' or not exists(select 1 from brands_private.rehearsal_goods_receipts gr join brands_private.rehearsal_goods_receipt_lines gl on gl.receipt_id=gr.id
    where gr.phase='posting' and gr.actor_id=auth.uid() and gl.movement_id=new.id and gr.po_id=new.related_purchase_order_id and gr.order_id=new.related_order_id and gr.tenant_id=new.tenant_id
    and new.movement_type='receive' and new.inventory_id is null and new.inventory_variant_id=gl.variant_id and new.inventory_product_id=gl.inventory_product_id and new.inventory_supplier_variant_id=gl.supplier_variant_id and new.inventory_supplier_product_id=gl.supplier_product_id
    and new.quantity_before=gl.before_qty and new.quantity_after=gl.after_qty and new.quantity_delta=gl.accepted_qty and new.location=gr.location and new.created_by=gr.actor_id and new.related_reservation_id is null) then raise exception 'Brands receipt movement authority required' using errcode='42501';end if;
 end if;
 return new;
end $$;
revoke all on function brands_private.rehearsal_receive_movement_hold() from public,anon,authenticated,service_role;
create trigger brands_rehearsal_receive_movement_hold before insert or update or delete on public.inventory_movements for each row execute function brands_private.rehearsal_receive_movement_hold();

create function public.rehearse_brands_receive_goods(p_request_id uuid,p_order_id uuid,p_po_id uuid,p_supplier_reference text,p_delivery_reference text,p_evidence text,p_lines jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
declare a brands_private.rehearsal_activation_receipts; r brands_private.rehearsal_purchase_receipts; ap brands_private.rehearsal_purchase_approvals; sc brands_private.rehearsal_supplier_confirmations; gr brands_private.rehearsal_goods_receipts; o public.orders; po public.purchase_orders; v public.inventory_variants; sv public.inventory_supplier_variants; item jsonb; x jsonb; normalized jsonb; rid uuid:=gen_random_uuid(); mid uuid; accepted numeric; damaged numeric; prior_qty numeric; ordered_qty numeric; remaining numeric; new_total numeric:=0; total_ordered numeric; prior_total numeric; next_status text; completed date; today date:=(clock_timestamp() at time zone 'Africa/Johannesburg')::date;
begin
 perform brands_private.require_preparation_reviewer();
 if coalesce(public.current_user_app_role(),'') not in ('admin','manager') then raise exception 'Receiving authority required' using errcode='42501';end if;
 if p_po_id is null or char_length(btrim(coalesce(p_supplier_reference,''))) not between 3 and 160 or char_length(btrim(coalesce(p_delivery_reference,''))) not between 3 and 160 or char_length(btrim(coalesce(p_evidence,''))) not between 8 and 500 or jsonb_typeof(p_lines) is distinct from 'array' then raise exception 'Invalid delivery evidence' using errcode='22023';end if;
 if jsonb_array_length(p_lines) not between 1 and 100 or exists(select 1 from jsonb_array_elements(p_lines) j where jsonb_typeof(j) is distinct from 'object') then raise exception 'Invalid receipt lines' using errcode='22023';end if;
 if exists(select 1 from jsonb_array_elements(p_lines) j where not (j ?& array['variant_id','supplier_variant_id','accepted_qty','damaged_qty']) or (select count(*) from jsonb_object_keys(j))<>4 or jsonb_typeof(j->'accepted_qty') is distinct from 'number' or jsonb_typeof(j->'damaged_qty') is distinct from 'number' or jsonb_typeof(j->'variant_id') is distinct from 'string' or jsonb_typeof(j->'supplier_variant_id') is distinct from 'string') then raise exception 'Invalid receipt line fields' using errcode='22023';end if;
 if exists(select 1 from jsonb_array_elements(p_lines) j group by (j->>'variant_id')::uuid having count(*)>1) then raise exception 'Duplicate receipt variant' using errcode='22023';end if;
 select jsonb_agg(j order by (j->>'variant_id')::uuid) into normalized from jsonb_array_elements(p_lines) j;
 select * into a from brands_private.rehearsal_activation_receipts where request_id=p_request_id and order_id=p_order_id and phase='frozen' and public.can_access_tenant(tenant_id) for update;
 if not found or not exists(select 1 from public.tenant_memberships m where m.auth_user_id=auth.uid() and m.tenant_id=a.tenant_id and m.status='active' and m.tenant_role in ('owner','admin','manager')) then raise exception 'Tenant receiving authority required' using errcode='42501';end if;
 select * into o from public.orders where id=a.order_id and tenant_id=a.tenant_id and client_id=a.client_id and source_invoice_id=a.invoice_id and source_quote_id=a.quote_id and status='confirmed' and is_test and excluded_from_reports for update;
 if not found then raise exception 'Order unavailable' using errcode='42501';end if;
 select * into r from brands_private.rehearsal_purchase_receipts where order_id=o.id and request_id=p_request_id and po_id=p_po_id and tenant_id=o.tenant_id and phase='frozen' for update;
 if not found then raise exception 'Purchase draft unavailable' using errcode='42501';end if;
 select z.* into po from public.purchase_orders z where z.id=r.po_id and z.linked_order_id=o.id and z.tenant_id=o.tenant_id and z.supplier_id=r.supplier_id and z.supplier_ids=array[r.supplier_id] and not z.is_archived and z.items=r.items and z.total=r.subtotal and z.subtotal=r.subtotal and z.total_amount=r.subtotal and z.tax=0 for update;
 if not found then raise exception 'Purchase snapshot changed' using errcode='40001';end if;
 select * into ap from brands_private.rehearsal_purchase_approvals where po_id=r.po_id and order_id=o.id and tenant_id=o.tenant_id and phase='frozen' and items=r.items and approved_total=r.subtotal for update;
 if not found then raise exception 'Approval unavailable' using errcode='42501';end if;
 select * into sc from brands_private.rehearsal_supplier_confirmations where po_id=r.po_id and order_id=o.id and tenant_id=o.tenant_id and supplier_id=r.supplier_id and approver_id=ap.approver_id and phase='frozen' and items=r.items and confirmed_total=r.subtotal and supplier_reference=btrim(p_supplier_reference) and order_date=po.order_date and expected_delivery=po.expected_delivery and expected_delivery=po.expected_date for update;
 if not found then raise exception 'Supplier confirmation unavailable' using errcode='42501';end if;
 select * into gr from brands_private.rehearsal_goods_receipts g where g.tenant_id=o.tenant_id and g.supplier_id=r.supplier_id and lower(g.delivery_reference)=lower(btrim(p_delivery_reference)) for update;
 if found then
  if gr.po_id<>po.id or gr.actor_id<>auth.uid() or gr.phase<>'frozen' or gr.input_lines is distinct from normalized or gr.evidence is distinct from btrim(p_evidence) then raise exception 'Existing delivery requires review' using errcode='40001';end if;
  return jsonb_build_object('receipt_id',gr.id,'status',po.status,'receipt_status',gr.result_status,'replayed',true,'release_enabled',false);
 end if;
 if po.status not in ('ordered','partial') or po.received_date is not null then raise exception 'Open supplier order required' using errcode='40001';end if;
 -- Lock every ordered variant in deterministic order, sharing the reservation lock domain.
 perform 1 from public.inventory_variants z where z.tenant_id=o.tenant_id and z.id in (select (j->>'inventory_variant_id')::uuid from jsonb_array_elements(r.items) j) order by z.id for update;
 select sum((j->>'quantity')::numeric) into total_ordered from jsonb_array_elements(r.items) j;
 select coalesce(sum(l.accepted_qty),0) into prior_total from brands_private.rehearsal_goods_receipt_lines l join brands_private.rehearsal_goods_receipts g on g.id=l.receipt_id where g.po_id=po.id and g.phase='frozen';
 -- Validate each exact line and cumulative cap before creating any movement.
 for x in select value from jsonb_array_elements(normalized) loop
  select value into item from jsonb_array_elements(r.items) where (value->>'inventory_variant_id')::uuid=(x->>'variant_id')::uuid and (value->>'supplier_variant_id')::uuid=(x->>'supplier_variant_id')::uuid;
  if not found then raise exception 'Ordered SKU required' using errcode='22023';end if;
  accepted:=(x->>'accepted_qty')::numeric; damaged:=(x->>'damaged_qty')::numeric; ordered_qty:=(item->>'quantity')::numeric;
  if accepted<0 or damaged<0 or accepted<>trunc(accepted) or damaged<>trunc(damaged) or accepted+damaged<=0 or accepted+damaged>1000000 then raise exception 'Invalid physical quantities' using errcode='22023';end if;
  select coalesce(sum(l.accepted_qty),0) into prior_qty from brands_private.rehearsal_goods_receipt_lines l join brands_private.rehearsal_goods_receipts g on g.id=l.receipt_id where g.po_id=po.id and g.phase='frozen' and l.variant_id=(x->>'variant_id')::uuid;
  if accepted+damaged>ordered_qty-prior_qty then raise exception 'Delivery exceeds outstanding quantity' using errcode='23514';end if;
  new_total:=new_total+accepted;
 end loop;
 remaining:=total_ordered-prior_total-new_total;
 if remaining<0 then raise exception 'Over receipt' using errcode='23514';end if;
 next_status:=case when remaining=0 then 'received' else 'partial' end;
 completed:=case when remaining=0 then today else null end;
 insert into brands_private.rehearsal_goods_receipts(id,po_id,order_id,tenant_id,supplier_id,actor_id,delivery_reference,evidence,location,input_lines,result_status,completed_date,phase)
 values(rid,po.id,o.id,o.tenant_id,r.supplier_id,auth.uid(),btrim(p_delivery_reference),btrim(p_evidence),'Joint X staging receiving',normalized,next_status,completed,'posting');
 for x in select value from jsonb_array_elements(normalized) loop
  select value into item from jsonb_array_elements(r.items) where (value->>'inventory_variant_id')::uuid=(x->>'variant_id')::uuid;
  accepted:=(x->>'accepted_qty')::numeric;damaged:=(x->>'damaged_qty')::numeric;
  select * into v from public.inventory_variants where id=(x->>'variant_id')::uuid and tenant_id=o.tenant_id and is_active for update;
  if not found or v.on_hand_qty<>trunc(v.on_hand_qty) or v.balance_verified_at is null or v.balance_verified_at>now() or v.balance_verified_at<now()-interval '24 hours' then raise exception 'Verified stock balance required' using errcode='23514';end if;
  select s.* into sv from public.inventory_supplier_variants s join public.inventory_supplier_products p on p.id=s.inventory_supplier_product_id and p.tenant_id=s.tenant_id where s.id=(x->>'supplier_variant_id')::uuid and s.inventory_variant_id=v.id and s.tenant_id=o.tenant_id and p.inventory_product_id=v.inventory_product_id and p.supplier_id=r.supplier_id and p.compatibility_status='exact' and p.approved_by is not null and p.approved_at is not null and s.is_active and p.is_active and s.supplier_sku=item->>'supplier_sku' for share of s,p;
  if not found then raise exception 'Supplier SKU mapping changed' using errcode='40001';end if;
  mid:=case when accepted>0 then gen_random_uuid() else null end;
  insert into brands_private.rehearsal_goods_receipt_lines(receipt_id,variant_id,supplier_variant_id,supplier_product_id,inventory_product_id,accepted_qty,damaged_qty,before_qty,after_qty,movement_id)
  values(rid,v.id,sv.id,sv.inventory_supplier_product_id,v.inventory_product_id,accepted,damaged,v.on_hand_qty,v.on_hand_qty+accepted,mid);
  if accepted>0 then
   update public.inventory_variants set on_hand_qty=v.on_hand_qty+accepted where id=v.id and tenant_id=o.tenant_id;
   insert into public.inventory_movements(id,tenant_id,inventory_product_id,inventory_variant_id,inventory_supplier_product_id,inventory_supplier_variant_id,movement_type,quantity_before,quantity_after,quantity_delta,location,reason,related_order_id,related_purchase_order_id,created_by)
   values(mid,o.tenant_id,v.inventory_product_id,v.id,sv.inventory_supplier_product_id,sv.id,'receive',v.on_hand_qty,v.on_hand_qty+accepted,accepted,'Joint X staging receiving','Brands delivery '||rid::text,o.id,po.id,auth.uid());
  end if;
 end loop;
 update public.purchase_orders set status=next_status,received_date=completed,updated_at=clock_timestamp() where id=po.id;
 update brands_private.rehearsal_goods_receipts set phase='frozen' where id=rid;
 return jsonb_build_object('receipt_id',rid,'status',next_status,'accepted_now',new_total,'outstanding',remaining,'replayed',false,'release_enabled',false);
end $$;
revoke all on function public.rehearse_brands_receive_goods(uuid,uuid,uuid,text,text,text,jsonb) from public,anon,authenticated,service_role;
grant execute on function public.rehearse_brands_receive_goods(uuid,uuid,uuid,text,text,text,jsonb) to authenticated;
